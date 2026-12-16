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
        let h = try await WriteHarness(clock: sendClock())
        let probe = ProbeGmail(h.gmail)
        let id = try h.newDraft()
        try await h.upload(id, drainer: h.drainer(api: h.gmail))
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        let gate = probe.pauseNext(.sendDraft)
        let stopped = h.drainer(api: probe)
        let pass = Task { await stopped.drainOnce() }
        try await eventually("drafts.send issued") { gate.reached }

        #expect(try h.store.requeueStaleInFlight(account: h.account, claimedBefore: h.clock.now.addingTimeInterval(1)) == 1)
        let next = OperationDrainer(account: h.account, store: h.store, api: h.gmail, clock: h.clock, storeClock: h.clock,
                                    ownerID: "next-owner")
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
}
