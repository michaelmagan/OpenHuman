import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanMIME
import OpenHumanStore
import Testing
@testable import OpenHumanSync

// A send must never go out twice and never overwrite or lose the user's text; failing visibly is acceptable
@Suite struct SendSafetyTests {
    private func ownMessageID(_ h: WriteHarness, _ id: DraftID) throws -> String {
        let account = try h.store.accounts().first { $0.id == h.account }
        return DraftMessage.messageID(for: try h.draft(id), account: account)
    }

    private func date(_ raw: String) -> Date? {
        lines(raw, startingWith: "date:").first
            .flatMap { MIMEDate.parse($0.dropFirst(5).trimmingCharacters(in: .whitespaces)) }
    }

    private let edited = DraftContent(to: [EmailAddress(email: "bob@example.com")], cc: [], bcc: [],
                                      subject: "Synthetic draft", bodyHTML: "<p>Edited after the send failed</p>",
                                      attachments: [])

    // Drains, moving the clock to each wake time, until the op is no longer pending
    private func drain(_ h: WriteHarness, _ drainer: OperationDrainer, until op: OperationID,
                       passes limit: Int = 1_000) async throws {
        var passes = 0
        while try h.store.operation(op)?.status == .pending, passes < limit {
            await drainer.drainOnce()
            guard try h.store.operation(op)?.status == .pending,
                  let wake = try h.store.nextWakeTime(account: h.account) else { break }
            h.instant.advance(by: .seconds(max(0, wake.timeIntervalSince(h.clock.now)) + 0.01))
            passes += 1
        }
    }

    // A send whose every try goes unanswered gives up as unconfirmed: the last try went out, but Gmail kept listing
    // the draft and did not show the copy. The copy shows again once this returns.
    private func sendUntilUnconfirmed(_ h: WriteHarness, _ probe: ProbeGmail, _ drainer: OperationDrainer,
                                      _ id: DraftID) async throws -> SendReceipt {
        let tries = OperationDrainer.maxSendAttempts
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        await h.gmail.failNext(.sendDraft, with: .transport(.timedOut), count: tries - 1)
        probe.hideSentCopies(true)
        h.advancePast(receipt)
        var armed = false
        var passes = 0
        while try h.store.operation(receipt.sendOperationID)?.status == .pending, passes < 500 {
            if !armed, await h.gmail.callCount(.sendDraft) == tries - 1 {
                await h.gmail.ambiguousFailureAfterCommit(.sendDraft)
                probe.keepListingNextSentDraft(looks: 10_000)
                armed = true
            }
            await drainer.drainOnce()
            guard let wake = try h.store.nextWakeTime(account: h.account) else { break }
            h.instant.advance(by: .seconds(max(0, wake.timeIntervalSince(h.clock.now)) + 0.01))
            passes += 1
        }
        #expect(try h.store.operation(receipt.sendOperationID)?.lastErrorCode == "send_unconfirmed")
        #expect(try h.draft(id).state == .failed)
        #expect(await h.gmail.callCount(.sendDraft) == tries)
        #expect(try await h.sentOnGmail().count == 1)
        probe.hideSentCopies(false)
        return receipt
    }

    // MARK: Finding a copy Gmail already sent

    @Test func aSentCopyThatKeptItsMessageButNotItsMessageIDIsFoundWhileSearchLags() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let probe = ProbeGmail(h.gmail)
        let drainer = h.drainer(api: probe)
        let id = try h.newDraft()
        try await h.upload(id, drainer: drainer)
        await h.gmail.setSendKeepsMessageID(true)
        await h.gmail.setSendReplacesMessageIDHeader(true)
        probe.hideSentLookups(true)
        await h.gmail.ambiguousFailureAfterCommit(.sendDraft)
        probe.keepListingNextSentDraft(looks: 2)
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        #expect(await drainer.drainOnce().retried == 1)
        #expect(try await h.sentOnGmail().count == 1, "Gmail sent it; only the answer was lost")

        h.instant.advance(by: .seconds(SendPipeline.settleDelay))
        #expect(await drainer.drainOnce().succeeded == 1)

        #expect(await h.gmail.callCount(.sendDraft) == 1, "found by the draft's own message, not by search")
        #expect(try await h.sentOnGmail().count == 1)
        #expect(try h.draft(id).state == .sent)
    }

    @Test func aSentCopySearchDoesNotListYetIsFoundInItsThread() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let probe = ProbeGmail(h.gmail)
        let drainer = h.drainer(api: probe)
        let id = try h.newDraft()
        try await h.upload(id, drainer: drainer)
        probe.hideSentLookups(true)
        await h.gmail.ambiguousFailureAfterCommit(.sendDraft)
        probe.keepListingNextSentDraft(looks: 2)
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        #expect(await drainer.drainOnce().retried == 1)

        h.instant.advance(by: .seconds(SendPipeline.settleDelay))
        #expect(await drainer.drainOnce().succeeded == 1)

        #expect(await h.gmail.callCount(.sendDraft) == 1)
        #expect(try await h.sentOnGmail().count == 1)
        #expect(try h.draft(id).state == .sent)
    }

    @Test func sendAgainAfterAnUnconfirmedSendGaveUpSendsNothingTwice() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let probe = ProbeGmail(h.gmail)
        let drainer = h.drainer(api: probe, events: events)
        let id = try h.newDraft()
        try await h.upload(id, drainer: drainer)
        let tries = OperationDrainer.maxSendAttempts
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        // Every try times out; the last one went out, but Gmail keeps listing the draft and has not indexed the copy
        await h.gmail.failNext(.sendDraft, with: .transport(.timedOut), count: tries - 1)
        probe.hideSentCopies(true)
        h.advancePast(receipt)
        var armed = false
        var passes = 0
        while try h.store.operation(receipt.sendOperationID)?.status == .pending, passes < 500 {
            if !armed, await h.gmail.callCount(.sendDraft) == tries - 1 {
                await h.gmail.ambiguousFailureAfterCommit(.sendDraft)
                probe.keepListingNextSentDraft(looks: 10_000)
                armed = true
            }
            await drainer.drainOnce()
            guard let wake = try h.store.nextWakeTime(account: h.account) else { break }
            h.instant.advance(by: .seconds(max(0, wake.timeIntervalSince(h.clock.now)) + 0.01))
            passes += 1
        }
        let op = try #require(try h.store.operation(receipt.sendOperationID))
        #expect(op.status == .failed && op.lastErrorCode == "send_unconfirmed")
        let failed = try h.draft(id)
        #expect(failed.state == .failed && failed.lastError == MailStore.unconfirmedSendError)
        #expect(events.sendFailures.map(\.0) == [id])
        #expect(await h.gmail.callCount(.sendDraft) == tries, "no send past the tries, however long it stayed unknown")
        #expect(try await h.sentOnGmail().count == 1)

        probe.hideSentCopies(false)
        let again = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(again)
        #expect(await drainer.drainOnce().succeeded == 1)
        #expect(await h.gmail.callCount(.sendDraft) == tries, "the first look of the new send found the sent copy")
        #expect(try await h.sentOnGmail().count == 1)
        #expect(try h.draft(id).state == .sent)
    }

    // MARK: Send again after an earlier send that may have gone out

    @Test func anEditSentAgainAfterAnUnconfirmedSendIsNotSentWhenTheLateCopyKeptOnlyItsMessage() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let probe = ProbeGmail(h.gmail)
        let drainer = h.drainer(api: probe, events: events)
        let id = try h.newDraft()
        let uploaded = try await h.upload(id, drainer: drainer)
        // The late copy keeps the draft's message id but gets a Message-ID of Gmail's own: only the first send's ids
        // can find it
        await h.gmail.setSendKeepsMessageID(true)
        await h.gmail.setSendReplacesMessageIDHeader(true)
        _ = try await sendUntilUnconfirmed(h, probe, drainer, id)
        let sends = await h.gmail.callCount(.sendDraft)

        _ = try h.store.updateDraft(id, content: edited, expectedVersion: nil)
        let again = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(again)
        try await drain(h, drainer, until: again.sendOperationID)

        #expect(await h.gmail.callCount(.sendDraft) == sends, "the edited text was not sent as a second message")
        #expect(try await h.sentOnGmail().count == 1)
        let op = try #require(try h.store.operation(again.sendOperationID))
        #expect(op.status == .failed && op.lastErrorCode == "earlier_version_sent")
        let kept = try h.draft(id)
        #expect(kept.state == .failed && kept.lastError == MailStore.earlierVersionSentError)
        #expect(kept.content.bodyHTML == edited.bodyHTML, "the edits are kept")
        #expect(kept.gmailDraftID != nil && kept.gmailMessageID != uploaded.gmailMessageID)
        #expect(events.sent.isEmpty)
    }

    @Test func aLateCopyOfAnEarlierVersionIsReportedAndTheEditsAreKeptNotMarkedSent() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let probe = ProbeGmail(h.gmail)
        let drainer = h.drainer(api: probe, events: events)
        let id = try h.newDraft()
        try await h.upload(id, drainer: drainer)
        _ = try await sendUntilUnconfirmed(h, probe, drainer, id)
        let sends = await h.gmail.callCount(.sendDraft)
        let failuresBefore = events.sendFailures.count

        _ = try h.store.updateDraft(id, content: edited, expectedVersion: nil)
        let again = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(again)
        try await drain(h, drainer, until: again.sendOperationID)

        #expect(try h.store.operation(again.sendOperationID)?.lastErrorCode == "earlier_version_sent")
        let kept = try h.draft(id)
        #expect(kept.state == .failed && kept.lastError == MailStore.earlierVersionSentError)
        #expect(kept.content.bodyHTML == edited.bodyHTML)
        let gmailDraft = try #require(kept.gmailDraftID)
        #expect(try await h.gmailDraftIDs().contains(gmailDraft.rawValue), "the edited version stays in Gmail Drafts")
        #expect(events.sendFailures.count == failuresBefore + 1 && events.sendFailures.last?.1 == MailStore.earlierVersionSentError)
        #expect(events.sent.isEmpty, "the draft is not reported sent with text that never went out")

        try await h.syncer.refreshDrafts()
        #expect(try h.draft(id).state == .failed)

        // Sending once more is refused the same way: a second message would carry the same Message-ID
        let third = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(third)
        try await drain(h, drainer, until: third.sendOperationID)
        #expect(try h.store.operation(third.sendOperationID)?.lastErrorCode == "earlier_version_sent")
        #expect(await h.gmail.callCount(.sendDraft) == sends)
        #expect(try await h.sentOnGmail().count == 1)
    }

    @Test(arguments: [false, true])
    func aCopyGmailConfirmedForAnEarlierSendIsNeverSentAgain(editedSince: Bool) async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let id = try h.newDraft()
        let uploaded = try await h.upload(id, drainer: drainer)
        // Only the id Gmail answered with can find this copy
        await h.gmail.setSendReplacesMessageIDHeader(true)
        let first = try h.store.send(id, undoWindow: .seconds(10), origin: .app)
        let sent = try await h.gmail.sendDraft(id: try #require(uploaded.gmailDraftID).rawValue)
        // An earlier build failed the send after Gmail answered, because recording it here kept failing
        try h.store.updateSendProgress(first.sendOperationID) {
            $0.issuedAt = h.clock.now
            $0.sends = 1
            $0.sentMessageID = sent.id
        }
        try h.store.fail(first.sendOperationID, code: "complete_failed",
                         message: "applied in Gmail but not recorded on this Mac", retryAt: nil)
        #expect(try h.draft(id).state == .failed)

        if editedSince { _ = try h.store.updateDraft(id, content: edited, expectedVersion: nil) }
        let again = try h.store.send(id, undoWindow: .zero, origin: .app)
        #expect(try h.store.sendProgress(again.sendOperationID).priorSentMessageID == sent.id)
        h.advancePast(again)
        try await drain(h, drainer, until: again.sendOperationID)

        #expect(await h.gmail.callCount(.sendDraft) == 1)
        #expect(try await h.sentOnGmail() == [sent.id])
        if editedSince {
            #expect(try h.store.operation(again.sendOperationID)?.lastErrorCode == "earlier_version_sent")
            #expect(try h.draft(id).content.bodyHTML == edited.bodyHTML)
            #expect(events.sent.isEmpty)
        } else {
            #expect(try h.draft(id).state == .sent)
            #expect(events.sent.map(\.1) == [GmailMessageID(sent.id)])
        }
    }

    // MARK: A check that keeps failing after a send

    @Test func aCheckGmailKeepsRefusingAfterAnUnansweredSendFailsADayLaterNotSendingForGood() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let id = try h.newDraft()
        try await h.upload(id, drainer: drainer)
        await h.gmail.ambiguousFailureAfterCommit(.sendDraft)
        await h.gmail.afterNext(.sendDraft) { gmail in
            gmail.failNext(.getDraft, with: .forbidden(reason: "accessNotConfigured", message: "synthetic refusal"),
                           count: 100_000)
        }
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        let issued = h.clock.now
        var stillSendingAfterAnHour = false
        var passes = 0
        while try h.store.operation(receipt.sendOperationID)?.status == .pending, passes < 1_000 {
            await drainer.drainOnce()
            if h.clock.now.timeIntervalSince(issued) > 3_600, try h.draft(id).state == .sending {
                stillSendingAfterAnHour = true
            }
            guard let wake = try h.store.nextWakeTime(account: h.account) else { break }
            h.instant.advance(by: .seconds(max(0, wake.timeIntervalSince(h.clock.now)) + 0.01))
            passes += 1
        }

        #expect(stillSendingAfterAnHour, "a refused check does not end the send at once")
        let op = try #require(try h.store.operation(receipt.sendOperationID))
        #expect(op.status == .failed && op.lastErrorCode == "send_unconfirmed")
        #expect(h.clock.now.timeIntervalSince(issued) >= SendPipeline.unconfirmedGiveUpAfter)
        let failed = try h.draft(id)
        #expect(failed.state == .failed && failed.lastError == MailStore.unconfirmedSendError)
        #expect(events.sendFailures.map(\.0) == [id])
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        #expect(try await h.sentOnGmail().count == 1)
    }

    // MARK: A Gmail draft that is gone

    @Test func aGoneDraftWhoseLookFailedIsLookedForAgainNotFailed() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let probe = ProbeGmail(h.gmail)
        let drainer = h.drainer(api: probe, events: events)
        let id = try h.newDraft()
        let gmailID = try #require(try await h.upload(id, drainer: drainer).gmailDraftID).rawValue
        let receipt = try h.store.send(id, undoWindow: .seconds(10), origin: .app)
        _ = try await h.gmail.sendDraft(id: gmailID)
        probe.hideSentCopies(true)
        await h.gmail.failNext(.listMessages, with: .server(status: 503, message: nil))
        h.advancePast(receipt)
        #expect(await drainer.drainOnce().retried == 1)
        #expect(try h.draft(id).state == .sending, "a failed look is not a missing copy")
        #expect(events.sendFailures.isEmpty)

        probe.hideSentCopies(false)
        h.instant.advance(by: .seconds(SendPipeline.settleDelay))
        #expect(await drainer.drainOnce().succeeded == 1)
        #expect(try h.draft(id).state == .sent)
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        #expect(await h.gmail.callCount(.createDraft) == 1, "the Gmail draft was not created again")
        #expect(try await h.sentOnGmail().count == 1)
    }

    @Test func aGoneDraftSentElsewhereIsFoundWhenSentAgainNotSentTwice() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let probe = ProbeGmail(h.gmail)
        let drainer = h.drainer(api: probe, events: events)
        let id = try h.newDraft()
        let uploaded = try await h.upload(id, drainer: drainer)
        let receipt = try h.store.send(id, undoWindow: .seconds(10), origin: .app)
        _ = try await h.gmail.sendDraft(id: try #require(uploaded.gmailDraftID).rawValue)
        probe.hideSentCopies(true)
        h.advancePast(receipt)
        #expect(await drainer.drainOnce().failed == 1)
        let failed = try h.draft(id)
        #expect(failed.state == .failed && failed.lastError == MailStore.gmailDraftGoneSendError)
        #expect(failed.gmailDraftID == uploaded.gmailDraftID)

        probe.hideSentCopies(false)
        let again = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(again)
        #expect(await drainer.drainOnce().succeeded == 1)
        #expect(try h.draft(id).state == .sent)
        #expect(await h.gmail.callCount(.createDraft) == 1, "the Gmail draft was not created again")
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        #expect(try await h.sentOnGmail().count == 1)
        #expect(events.sent.map(\.0) == [id])
    }

    // MARK: Nothing sent and the check is refused

    @Test func aRefusedLookBeforeAnySendFailsWhereTheUserSeesIt() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let id = try h.newDraft()
        try await h.upload(id, drainer: drainer)
        await h.gmail.failNext(.getDraft, with: .forbidden(reason: "insufficientPermissions", message: "synthetic refusal"),
                               count: 10_000)
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        #expect(await drainer.drainOnce().failed == 1)
        #expect(try h.store.operation(receipt.sendOperationID)?.status == .failed)
        #expect(try h.draft(id).state == .failed)
        #expect(events.sendFailures.map(\.0) == [id])
        #expect(await h.gmail.callCount(.sendDraft) == 0)
        #expect(try await h.sentOnGmail().isEmpty)
    }

    // MARK: Waiting after a send that may have reached Gmail

    @Test(.timeLimit(.minutes(1))) func aSendRequeuedAfterItsOwnerStoppedMidSendIsNotSentAgainBeforeTheWait() async throws {
        let h = try await WriteHarness(clock: sendClock(), onDisk: true)
        let probe = ProbeGmail(h.gmail)
        let id = try h.newDraft()
        try await h.upload(id, drainer: h.drainer(api: h.gmail))
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        let gate = probe.pauseNext(.sendDraft)
        let stopped = h.drainer(api: probe)
        let pass = Task { await stopped.drainOnce() }
        try await eventually("drafts.send issued") { gate.reached }

        // The claimer is a process this store cannot see: while its drafts.send may still run, the send stays its own
        #expect(try h.store.requeueStaleInFlight(account: h.account, claimedBefore: h.clock.now.addingTimeInterval(1)) == 0)
        let next = OperationDrainer(account: h.account, store: h.store, api: h.gmail, clock: h.clock, storeClock: h.clock,
                                    ownerID: "next-owner")
        #expect(await next.drainOnce().claimed == 0)
        #expect(try h.store.operation(receipt.sendOperationID)?.status == .inFlight)

        // Once the lease has run out, the claimer is taken for gone; the requeued send still waits before it looks
        let aged = Int64((MailStore.sendCallLease + 1) * 1000)
        try executeOnStoreFile(h, """
            UPDATE pending_operations SET updated_at = updated_at - \(aged) WHERE op_id = \(receipt.sendOperationID.rawValue)
            """)
        #expect(try h.store.requeueStaleInFlight(account: h.account, claimedBefore: h.clock.now.addingTimeInterval(1)) == 1)
        #expect(await next.drainOnce().released == 1)
        h.instant.advance(by: .seconds(SendPipeline.settleDelay / 2))
        #expect(await next.drainOnce().claimed == 0)
        #expect(await h.gmail.callCount(.sendDraft) == 0, "the requeued send did not send again before the wait")

        gate.open()
        _ = await pass.value
        h.instant.advance(by: .seconds(SendPipeline.settleDelay))
        await next.drainOnce()
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        #expect(try await h.sentOnGmail().count == 1)
        #expect(try h.draft(id).state == .sent)
    }

    // A 429 with the longest Retry-After, or a call cut off at the transport's hard cap, still ends inside the lease
    @Test func theRequeueLeaseOutlastsTheLongestDraftsSendCall() throws {
        let cap = GmailClient.sendDraftTimeout.timeInterval * 4
        #expect(GmailClient.sendDraftMaxDuration(policy: .background) >= 7 * cap + 6 * 300)
        #expect(MailStore.sendCallLease >= GmailClient.sendDraftDurationLimit + SendPipeline.settleMargin)
        let standard = GmailClient.boundedForSendDraft(.background)
        #expect(standard.maxAttempts == RetryPolicy.background.maxAttempts
                && standard.maxRetryAfter == RetryPolicy.background.maxRetryAfter, "the default policy is not cut down")

        // A configured policy that could outrun the lease is cut down to fit it
        let long = RetryPolicy(maxAttempts: 20, baseDelay: .seconds(1), maxDelay: .seconds(64), maxRetryAfter: .seconds(3_600))
        #expect(GmailClient.sendDraftMaxDuration(policy: long) > GmailClient.sendDraftDurationLimit)
        let bounded = GmailClient.boundedForSendDraft(long)
        #expect(GmailClient.sendDraftMaxDuration(policy: bounded) <= GmailClient.sendDraftDurationLimit)
        #expect(bounded.maxAttempts >= 1)
        let client = GmailClient(accountEmail: "me@example.com", tokens: StaticTokenProvider(),
                                 transport: FakeGmailTransport(FakeGmail(clock: sendClock(), startDate: mailStart)),
                                 config: GmailClientConfig(retryBackground: long, userAgent: "OpenHumanMail/test"),
                                 clock: sendClock(), metrics: nil)
        #expect(client.sendDraftMaxDuration <= GmailClient.sendDraftDurationLimit)
    }

    // MARK: Rebuilding for a fresh Date

    @Test func aStaleDraftWhoseAttachmentCannotBeReadIsSentAsGmailHoldsIt() async throws {
        let h = try await WriteHarness(clock: sendClock(), onDisk: true)
        defer { try? FileManager.default.removeItem(at: h.store.location.directory) }
        let drainer = h.drainer(api: try h.client)
        let pdf = Data("%PDF-1.4 synthetic attachment".utf8)
        let id = try h.newDraft()
        let folder = h.store.location.draftsDirectory.appendingPathComponent(id.rawValue, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try pdf.write(to: folder.appendingPathComponent("a.pdf"))
        let attachment = DraftAttachment(localPath: "Drafts/\(id.rawValue)/a.pdf", filename: "synthetic.pdf",
                                         mimeType: "application/pdf", size: pdf.count, isInline: false)
        _ = try h.store.updateDraft(id, content: DraftContent(to: [EmailAddress(email: "bob@example.com")], cc: [], bcc: [],
                                                              subject: "With attachment", bodyHTML: "<p>See attached</p>",
                                                              attachments: [attachment]), expectedVersion: nil)
        try await h.upload(id, drainer: drainer)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("a.pdf"))
        h.instant.advance(by: .seconds(3_600))
        await h.gmail.resetAccounting()

        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        #expect(await drainer.drainOnce().succeeded == 1)

        #expect(await h.gmail.callCount(.updateDraft) == 0)
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        #expect(h.uploads().count == 1, "Gmail's complete copy went out; nothing was uploaded in its place")
        #expect(try await h.sentOnGmail().count == 1)
        #expect(try h.draft(id).state == .sent)
    }

    @Test func aStaleDraftWhoseRebuiltCopyGmailRefusesIsSentAsGmailHoldsIt() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: h.gmail)
        let id = try h.newDraft()
        try await h.upload(id, drainer: drainer)
        h.instant.advance(by: .seconds(3_600))
        await h.gmail.resetAccounting()
        await h.gmail.failNext(.updateDraft, with: .payloadTooLarge)

        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        #expect(await drainer.drainOnce().succeeded == 1)

        #expect(await h.gmail.callCount(.updateDraft) == 1)
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        #expect(try await h.sentOnGmail().count == 1)
        #expect(try h.draft(id).state == .sent)
    }

    @Test func aStaleDraftWrittenElsewhereIsSentAsGmailHoldsItNotRebuilt() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: h.gmail)
        let (gmailDraftID, gmailMessageID) = await h.gmail.seedDraft(subject: "Written on the phone")
        try await h.syncer.refreshDrafts()
        let id = try #require(try h.store.draft(account: h.account, gmailDraftID: GmailDraftID(gmailDraftID))).id
        let written = try await h.rawOnGmail(gmailMessageID)
        h.instant.advance(by: .seconds(3_600))
        await h.gmail.resetAccounting()

        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        #expect(await drainer.drainOnce().succeeded == 1)

        #expect(await h.gmail.callCount(.updateDraft) == 0, "a draft this app did not write is not rebuilt")
        let sent = try #require(try await h.sentOnGmail().first)
        let delivered = try await h.rawOnGmail(sent)
        #expect(lines(delivered, startingWith: "message-id:") == lines(written, startingWith: "message-id:"))
        #expect(lines(delivered, startingWith: "date:") == lines(written, startingWith: "date:"))
    }

    // MARK: Edits made elsewhere

    @Test func anEditElsewhereWhileTheSendRebuildsTheDraftIsHeldNotOverwritten() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let probe = ProbeGmail(h.gmail)
        let drainer = h.drainer(api: probe, events: events)
        let id = try h.newDraft()
        let gmailDraftID = try #require(try await h.upload(id, drainer: drainer).gmailDraftID).rawValue
        h.instant.advance(by: .seconds(3_600))
        await h.gmail.resetAccounting()
        probe.afterNextMetadataLook { gmail, draft in
            _ = try? await gmail.updateDraft(id: draft.id, rawRFC822: rawDraft(subject: "Edited during the send",
                                                                                 to: "bob@example.com",
                                                                                 body: "Synthetic phone edit"),
                                             threadID: nil)
        }

        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        #expect(await drainer.drainOnce().failed == 1)

        #expect(try h.store.operation(receipt.sendOperationID)?.lastErrorCode == "remote_changed")
        #expect(await h.gmail.callCount(.updateDraft) == 1, "only the edit made elsewhere was written")
        #expect(await h.gmail.callCount(.sendDraft) == 0)
        let onGmail = try await h.gmail.getDraft(id: gmailDraftID, format: .metadata)
        #expect(SendPipeline.header("Subject", of: onGmail) == "Edited during the send")
        #expect(try h.draft(id).lastError == MailStore.remoteChangedSendError)
        #expect(events.sendFailures.map(\.0) == [id])
    }

    @Test func anEditElsewhereCarryingOurMessageIDAfterAnUnansweredRebuildIsHeld() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: h.gmail)
        let id = try h.newDraft()
        let gmailDraftID = try #require(try await h.upload(id, drainer: drainer).gmailDraftID).rawValue
        let ours = try ownMessageID(h, id)
        h.instant.advance(by: .seconds(3_600))
        await h.gmail.ambiguousFailureAfterCommit(.updateDraft)

        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        #expect(await drainer.drainOnce().retried == 1)
        _ = try await h.gmail.updateDraft(id: gmailDraftID,
                                          rawRFC822: rawDraft(subject: "Edited elsewhere", to: "bob@example.com",
                                                              body: "Synthetic edit keeping the Message-ID",
                                                              headers: ["Message-ID": ours,
                                                                        "Date": "Mon, 12 Oct 2026 09:00:00 +0000"]),
                                          threadID: nil)
        await h.gmail.resetAccounting()

        h.instant.advance(by: OperationDrainer.backoff(attempts: 0))
        #expect(await drainer.drainOnce().failed == 1)

        #expect(try h.store.operation(receipt.sendOperationID)?.lastErrorCode == "remote_changed")
        #expect(await h.gmail.callCount(.updateDraft) == 0, "the edit made elsewhere is not overwritten")
        #expect(await h.gmail.callCount(.sendDraft) == 0)
        let onGmail = try await h.gmail.getDraft(id: gmailDraftID, format: .metadata)
        #expect(SendPipeline.header("Subject", of: onGmail) == "Edited elsewhere")
    }

    @Test(.timeLimit(.minutes(1))) func aRebuildThatReachedGmailBeforeItWasCancelledIsKnownAsOurOwn() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let probe = ProbeGmail(h.gmail)
        let drainer = h.drainer(api: probe, events: events)
        let id = try h.newDraft()
        try await h.upload(id, drainer: drainer)
        h.instant.advance(by: .seconds(3_600))
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        let hold = probe.holdAfterCommit(.updateDraft)
        let pass = Task { await drainer.drainOnce() }
        await hold.arrival()
        pass.cancel()
        let cut = await pass.value
        #expect(hold.wasCancelled && cut.failed == 0)
        #expect(try h.store.operation(receipt.sendOperationID)?.status == .pending)

        #expect(await drainer.drainOnce().succeeded == 1)

        #expect(events.sendFailures.isEmpty, "our own upload is not taken for an edit made elsewhere")
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        let upload = try #require(probe.lastUploadBeforeSend)
        let sent = try #require(try await h.sentOnGmail().first)
        #expect(date(try await h.rawOnGmail(sent)) == date(upload), "the rebuilt copy, dated when it was sent, went out")
        #expect(try h.draft(id).state == .sent)
    }

    // MARK: Follow-ups: history after cleanup, late copies after our own send, Send again after a missing copy

    @Test func anEditKeptAfterAnEarlierVersionWentOutIsStillNotMarkedSentOnceOldRecordsAreCleanedUp() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let probe = ProbeGmail(h.gmail)
        let drainer = h.drainer(api: probe, events: events)
        let id = try h.newDraft()
        try await h.upload(id, drainer: drainer)
        let first = try await sendUntilUnconfirmed(h, probe, drainer, id)
        let sends = await h.gmail.callCount(.sendDraft)

        _ = try h.store.updateDraft(id, content: edited, expectedVersion: nil)
        let second = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(second)
        try await drain(h, drainer, until: second.sendOperationID)
        #expect(try h.store.operation(second.sendOperationID)?.lastErrorCode == "earlier_version_sent")

        // Eight days later the cleanup runs; the draft is neither sent nor discarded, so its send records stay
        try h.store.garbageCollectOperations(now: Date().addingTimeInterval(8 * 86_400))
        #expect(try h.store.operation(first.sendOperationID)?.status == .cancelled, "kept, but no longer a failure")
        #expect(try h.store.operation(second.sendOperationID)?.status == .cancelled)

        let retry = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(retry)
        try await drain(h, drainer, until: retry.sendOperationID)

        #expect(try h.store.operation(retry.sendOperationID)?.lastErrorCode == "earlier_version_sent")
        #expect(await h.gmail.callCount(.sendDraft) == sends)
        #expect(try await h.sentOnGmail().count == 1)
        let kept = try h.draft(id)
        #expect(kept.state == .failed && kept.lastError == MailStore.earlierVersionSentError)
        #expect(kept.content.bodyHTML == edited.bodyHTML, "the edits are kept")
        #expect(events.sent.isEmpty, "no draft is marked sent with text that never went out")
    }

    @Test func aLateCopyOfAnEarlierVersionFoundAfterThisSendsOwnTryIsNotTakenAsThisSendsCopy() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let probe = ProbeGmail(h.gmail)
        let drainer = h.drainer(api: probe, events: events)
        let id = try h.newDraft()
        try await h.upload(id, drainer: drainer)
        _ = try await sendUntilUnconfirmed(h, probe, drainer, id)
        let sends = await h.gmail.callCount(.sendDraft)

        // The edit's first look misses the earlier copy; its drafts.send fails without sending
        probe.hideSentCopies(true)
        _ = try h.store.updateDraft(id, content: edited, expectedVersion: nil)
        let again = try h.store.send(id, undoWindow: .zero, origin: .app)
        await h.gmail.failNext(.sendDraft, with: .server(status: 503, message: nil))
        h.advancePast(again)
        await drainer.drainOnce()
        #expect(await h.gmail.callCount(.sendDraft) == sends + 1)
        #expect(try h.store.operation(again.sendOperationID)?.status == .pending)
        #expect(try h.store.sendProgress(again.sendOperationID).issuedAt != nil)

        // The earlier copy shows up while the edited Gmail draft is still there
        probe.hideSentCopies(false)
        try await drain(h, drainer, until: again.sendOperationID)

        #expect(try h.store.operation(again.sendOperationID)?.lastErrorCode == "earlier_version_sent")
        #expect(await h.gmail.callCount(.sendDraft) == sends + 1, "nothing was sent after the copy turned up")
        #expect(try await h.sentOnGmail().count == 1)
        let kept = try h.draft(id)
        // This send's own try may have gone out, so the user is not told the changes were not sent
        #expect(kept.state == .failed && kept.lastError == MailStore.thisOrEarlierVersionSentError)
        #expect(kept.content.bodyHTML == edited.bodyHTML)
        let gmailDraft = try #require(kept.gmailDraftID)
        #expect(try await h.gmailDraftIDs().contains(gmailDraft.rawValue), "the edited version stays in Gmail Drafts")
        #expect(events.sent.isEmpty)
        try await h.syncer.refreshDrafts()
        #expect(try h.draft(id).state == .failed, "the drafts sweep keeps the text")
    }

    @Test func sendAgainAfterTheSentCopyWentMissingCreatesTheDraftAgainAndSendsOnce() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let id = try h.newDraft()
        let gmailDraftID = try #require(try await h.upload(id, drainer: drainer).gmailDraftID).rawValue
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        // The send times out before Gmail takes it, then the Gmail draft is deleted elsewhere
        await h.gmail.failNext(.sendDraft, with: .transport(.timedOut))
        h.advancePast(receipt)
        #expect(await drainer.drainOnce().retried == 1)
        try await h.gmail.deleteDraft(id: gmailDraftID)
        try await drain(h, drainer, until: receipt.sendOperationID)

        let missing = try #require(try h.store.operation(receipt.sendOperationID))
        #expect(missing.status == .failed && missing.lastErrorCode == "sent_copy_missing")
        #expect(try h.store.sendProgress(receipt.sendOperationID).emptyLooks == OperationDrainer.maxSendAttempts)
        #expect(try h.draft(id).lastError == MailStore.sentCopyMissingSendError)
        #expect(try await h.sentOnGmail().isEmpty)

        let again = try h.store.send(id, undoWindow: .zero, origin: .app)
        let carried = try h.store.sendProgress(again.sendOperationID)
        #expect(carried.recreateGoneDraft && carried.emptyLooks == 0, "the new send does not inherit the old looks")
        h.advancePast(again)
        try await drain(h, drainer, until: again.sendOperationID)

        #expect(try h.store.operation(again.sendOperationID)?.status == .succeeded)
        #expect(await h.gmail.callCount(.createDraft) == 2, "the Gmail draft was created again")
        #expect(await h.gmail.callCount(.sendDraft) == 2, "the timed-out try and one real send")
        #expect(try await h.sentOnGmail().count == 1)
        #expect(try h.draft(id).state == .sent)
        #expect(events.sent.map(\.0) == [id])
    }
}
