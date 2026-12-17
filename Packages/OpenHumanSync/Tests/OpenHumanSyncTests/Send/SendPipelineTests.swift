import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanMIME
import OpenHumanStore
import Testing
@testable import OpenHumanSync

@Suite struct SendPipelineTests {
    @Test func undoInsideTheWindowNeverSends() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: h.gmail)
        let id = try h.newDraft()
        let receipt = try h.store.send(id, undoWindow: .seconds(10), origin: .app)
        await drainer.drainOnce()
        #expect(await h.gmail.callCount(.createDraft) == 1)
        #expect(await h.gmail.callCount(.sendDraft) == 0)
        #expect(try h.store.cancelSend(receipt))
        h.advancePast(receipt)
        await drainer.drainOnce()
        #expect(await h.gmail.callCount(.sendDraft) == 0)
        #expect(try h.draft(id).state == .editing)
        #expect(try await h.sentOnGmail().isEmpty)
        #expect(try await h.gmailDraftIDs().count == 1)
    }

    @Test func afterTheWindowItSendsExactlyOnceThroughTheClientStack() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: try h.client, events: events)
        let id = try h.newDraft()
        let receipt = try h.store.send(id, undoWindow: .seconds(10), origin: .app)
        await drainer.drainOnce()
        #expect(await h.gmail.callCount(.sendDraft) == 0)
        h.advancePast(receipt)
        let report = await drainer.drainOnce()
        #expect(report.succeeded == 1 && report.failed == 0)
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        let sent = try await h.sentOnGmail()
        #expect(sent.count == 1)
        #expect(try h.draft(id).state == .sent)
        #expect(events.sent.map(\.0) == [id] && events.sent.first?.1?.rawValue == sent.first)
        let stored = try #require(try h.store.message(account: h.account, gmailMessageID: GmailMessageID(sent[0])))
        #expect(stored.subject == "Synthetic draft" && stored.labelIDs.contains(GmailLabelID("SENT")))
        #expect(stored.to.map(\.email) == ["bob@example.com"])
        #expect(try await h.gmailDraftIDs().isEmpty)
        #expect(await drainer.drainOnce().claimed == 0)
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        let writes = h.wire.nonGETRequests.map { "\($0.method) \($0.url.path())" }
        #expect(writes == ["POST /upload/gmail/v1/users/me/drafts", "POST /gmail/v1/users/me/drafts/send"])
        try await h.syncer.sync(reason: "poll")
        #expect(try h.draft(id).state == .sent)
        #expect(try await h.sentOnGmail().count == 1)
    }

    // Sends one draft whose sent copy Gmail gives with its HTML part by attachment ID, and returns the stored copy
    private func sendWithHTMLByAttachmentID(_ h: WriteHarness, served: String,
                                            partFailure: GmailError?) async throws -> MessageItem {
        let drainer = h.drainer(api: h.gmail)
        let id = try h.newDraft(html: "<p>Our own copy</p>")
        let receipt = try h.store.send(id, undoWindow: .seconds(10), origin: .app)
        await drainer.drainOnce()
        await h.gmail.setSentHTMLByAttachmentID(served)
        if let partFailure { await h.gmail.failNext(.getAttachment, with: partFailure) }
        h.advancePast(receipt)
        let report = await drainer.drainOnce()
        #expect(report.succeeded == 1 && report.failed == 0)
        #expect(try h.draft(id).state == .sent)
        let sent = try await h.sentOnGmail()
        let first = try #require(sent.first)
        let stored = try #require(try h.store.message(account: h.account, gmailMessageID: GmailMessageID(first)))
        return stored
    }

    @Test func aSentCopyWhoseHTMLPartIsServedStoresGmailsCopy() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let stored = try await sendWithHTMLByAttachmentID(h, served: "<p>Served by Gmail</p>", partFailure: nil)
        #expect(await h.gmail.callCount(.getAttachment) == 1)
        #expect(stored.attachments.isEmpty, "the HTML part is the body, not a file")
        let body = try #require(try h.store.body(stored.id))
        #expect(body.html?.contains("Served by Gmail") == true)
    }

    @Test func aSentCopyWhoseHTMLPartMayDownloadLaterStoresOurOwnCopy() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let stored = try await sendWithHTMLByAttachmentID(h, served: "<p>Served by Gmail</p>",
                                                          partFailure: .server(status: 503, message: nil))
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        #expect(stored.attachments.isEmpty)
        let body = try #require(try h.store.body(stored.id))
        #expect(body.html?.contains("Our own copy") == true)
    }

    @Test func aSentCopyWhoseHTMLPartGmailRefusesStoresOurOwnCopy() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let stored = try await sendWithHTMLByAttachmentID(h, served: "<p>Served by Gmail</p>",
                                                          partFailure: .notFound("attachment"))
        #expect(stored.attachments.isEmpty, "the HTML version is not listed as a file")
        let body = try #require(try h.store.body(stored.id))
        #expect(body.html?.contains("Our own copy") == true)
    }

    @Test func offlineAtTheWindowEndCommitsButTheSendStaysCancellable() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: h.gmail)
        let id = try h.newDraft()
        let receipt = try h.store.send(id, undoWindow: .seconds(10), origin: .app)
        await drainer.drainOnce()
        await h.gmail.failNext(.sendDraft, with: .transport(.notConnected))
        h.advancePast(receipt)
        let report = await drainer.drainOnce()
        #expect(report.released == 1 && report.retried == 0)
        let op = try #require(try h.store.operation(receipt.sendOperationID))
        #expect(op.status == .pending && op.attempts == 0)
        #expect(try h.store.dueItems(account: h.account, now: h.clock.now.addingTimeInterval(7200)).overdueUndoSends.isEmpty)
        #expect(try h.store.cancelSend(receipt))
        #expect(try h.draft(id).state == .editing)
        #expect(try await h.sentOnGmail().isEmpty)
    }

    @Test func sendComposedOfflineIsCommittedAtTheWindowEndEvenBeforeItsUpload() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: h.gmail)
        let id = try h.newDraft()
        let receipt = try h.store.send(id, undoWindow: .seconds(10), origin: .app)
        h.catchUp(to: receipt, undoWindow: .seconds(10))
        await h.gmail.failNext(.createDraft, with: .transport(.notConnected))
        await drainer.drainOnce()
        h.advancePast(receipt)
        await drainer.drainOnce()
        let send = try #require(try h.store.operation(receipt.sendOperationID))
        #expect(send.status == .pending && send.attempts == 0)
        #expect(try h.store.dueItems(account: h.account, now: h.clock.now.addingTimeInterval(7200)).overdueUndoSends.isEmpty)
        h.instant.advance(by: .seconds(7200))
        _ = try h.store.requeueStaleInFlight(account: h.account, claimedBefore: h.clock.now)
        await h.drainer(api: h.gmail).drainOnce()
        #expect(try await h.sentOnGmail().count == 1)
        #expect(try h.draft(id).state == .sent)
        #expect(await h.gmail.callCount(.sendDraft) == 1)
    }

    @Test func committedOfflineSendIsNotUndoneByARelaunchAndSendsOnceOnline() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let id = try h.newDraft()
        let receipt = try h.store.send(id, undoWindow: .seconds(10), origin: .app)
        await h.drainer(api: h.gmail).drainOnce()
        await h.gmail.failNext(.sendDraft, with: .transport(.notConnected))
        h.advancePast(receipt)
        await h.drainer(api: h.gmail).drainOnce()
        h.instant.advance(by: .seconds(7200))
        #expect(try h.store.requeueStaleInFlight(account: h.account, claimedBefore: h.clock.now) == 0)
        #expect(try h.store.dueItems(account: h.account, now: h.clock.now).overdueUndoSends.isEmpty)
        let report = await h.drainer(api: h.gmail).drainOnce()
        #expect(report.succeeded == 1)
        #expect(try await h.sentOnGmail().count == 1)
        #expect(try h.store.operation(receipt.sendOperationID)?.status == .succeeded)
        #expect(await h.gmail.callCount(.sendDraft) == 2)
    }

    @Test func ambiguousFailureAfterCommitSendsExactlyOnce() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let id = try h.newDraft()
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        await h.gmail.ambiguousFailureAfterCommit(.sendDraft)
        h.advancePast(receipt)
        let report = await drainer.drainOnce()
        #expect(report.succeeded == 2)
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        let sent = try await h.sentOnGmail()
        #expect(sent.count == 1)
        #expect(try h.draft(id).state == .sent)
        #expect(events.sent.first?.1?.rawValue == sent.first)
        #expect(try h.store.message(account: h.account, gmailMessageID: GmailMessageID(sent[0])) != nil)
        h.instant.advance(by: .seconds(600))
        #expect(await drainer.drainOnce().claimed == 0)
        #expect(await h.gmail.callCount(.sendDraft) == 1)
    }

    @Test func ambiguousFailureBeforeCommitRetriesAndSendsOnce() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: h.gmail)
        let id = try h.newDraft()
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        await h.gmail.failNext(.sendDraft, with: .transport(.timedOut))
        h.advancePast(receipt)
        let report = await drainer.drainOnce()
        #expect(report.retried == 1)
        let op = try #require(try h.store.operation(receipt.sendOperationID))
        #expect(op.status == .pending && op.attempts == 1)
        #expect(try h.draft(id).state == .sending)
        #expect(try !h.store.cancelSend(receipt))
        #expect(try await h.sentOnGmail().isEmpty)
        h.instant.advance(by: OperationDrainer.backoff(attempts: 0))
        #expect(await drainer.drainOnce().claimed == 0, "an unanswered send is not tried again after a few seconds")
        h.instant.advance(by: .seconds(SendPipeline.settleDelay))
        #expect(await drainer.drainOnce().succeeded == 1)
        #expect(try await h.sentOnGmail().count == 1)
        #expect(await h.gmail.callCount(.sendDraft) == 2)
        #expect(await h.gmail.callCount(.getDraft) == 3)
        #expect(await h.gmail.callCount(.listMessages) >= 1, "it looked for a sent copy before sending again")
    }

    @Test func aFailedCheckRecordsTheAttemptAndLooksAgainBeforeEverResending() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: h.gmail)
        let id = try h.newDraft()
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        await h.gmail.ambiguousFailureAfterCommit(.sendDraft)
        await h.gmail.afterNext(.sendDraft) { gmail in gmail.failNext(.getDraft, with: .transport(.notConnected)) }
        h.advancePast(receipt)
        let report = await drainer.drainOnce()
        #expect(report.retried == 1)
        var op = try #require(try h.store.operation(receipt.sendOperationID))
        #expect(op.attempts == 1 && op.lastErrorCode == "send_unconfirmed")
        #expect(try !h.store.cancelSend(receipt))
        await h.gmail.failNext(.getDraft, with: .transport(.notConnected))
        h.instant.advance(by: .seconds(SendPipeline.settleDelay))
        #expect(await drainer.drainOnce().released == 1)
        op = try #require(try h.store.operation(receipt.sendOperationID))
        #expect(op.status == .pending && op.attempts == 1)
        h.instant.advance(by: OperationDrainer.unconfirmedRetry)
        #expect(await drainer.drainOnce().succeeded == 1)
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        #expect(try await h.sentOnGmail().count == 1)
        #expect(try h.draft(id).state == .sent)
    }

    @Test func aCopyThatCannotBeFoundEndsFailedWithItsTextKeptAfterAFewLooks() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let probe = ProbeGmail(h.gmail)
        probe.hideSentLookups(true)
        await h.gmail.setSendReplacesMessageIDHeader(true)
        let drainer = h.drainer(api: probe, events: events)
        let id = try h.newDraft()
        let uploaded = try await h.upload(id, drainer: drainer)
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        await h.gmail.ambiguousFailureAfterCommit(.sendDraft)
        h.advancePast(receipt)
        await drainer.drainOnce()
        var passes = 0
        while try h.store.operation(receipt.sendOperationID)?.status == .pending, passes < 100 {
            guard let wake = try h.store.nextWakeTime(account: h.account) else { break }
            h.instant.advance(by: .seconds(max(0, wake.timeIntervalSince(h.clock.now)) + 0.01))
            await drainer.drainOnce()
            passes += 1
        }
        let op = try #require(try h.store.operation(receipt.sendOperationID))
        #expect(op.status == .failed && op.lastErrorCode == "sent_copy_missing")
        #expect(try h.store.sendProgress(receipt.sendOperationID).emptyLooks == OperationDrainer.maxSendAttempts)
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        #expect(try await h.sentOnGmail().count == 1)
        #expect(events.sent.isEmpty, "a copy nobody found is not reported as sent")
        #expect(events.sendFailures.map(\.0) == [id])
        let failed = try h.draft(id)
        #expect(failed.state == .failed && failed.lastError == MailStore.sentCopyMissingSendError)
        #expect(failed.content.subject == "Synthetic draft" && failed.gmailDraftID == uploaded.gmailDraftID)

        try await h.syncer.refreshDrafts()
        #expect(try h.draft(id).state == .failed, "the drafts sweep keeps the text of a send that may not have gone out")
    }

    @Test func sendsThatTimedOutDoNotCountAsLooksForTheSentCopy() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let probe = ProbeGmail(h.gmail)
        probe.hideSentLookups(true)
        await h.gmail.setSendReplacesMessageIDHeader(true)
        let drainer = h.drainer(api: probe)
        let id = try h.newDraft()
        try await h.upload(id, drainer: drainer)
        let tries = OperationDrainer.maxSendAttempts
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        // Every try but the last times out before Gmail takes it; the last goes out and its answer is lost
        await h.gmail.failNext(.sendDraft, with: .transport(.timedOut), count: tries - 1)
        h.advancePast(receipt)
        var armed = false
        var firstEmptyLook: OperationItem?
        var passes = 0
        while try h.store.operation(receipt.sendOperationID)?.status == .pending, passes < 500 {
            if !armed, await h.gmail.callCount(.sendDraft) == tries - 1 {
                await h.gmail.ambiguousFailureAfterCommit(.sendDraft)
                armed = true
            }
            await drainer.drainOnce()
            if firstEmptyLook == nil, try h.store.sendProgress(receipt.sendOperationID).emptyLooks == 1 {
                firstEmptyLook = try h.store.operation(receipt.sendOperationID)
            }
            guard let wake = try h.store.nextWakeTime(account: h.account) else { break }
            h.instant.advance(by: .seconds(max(0, wake.timeIntervalSince(h.clock.now)) + 0.01))
            passes += 1
        }
        let first = try #require(firstEmptyLook)
        #expect(first.attempts >= tries, "the timeouts alone would have used up the op's attempts")
        #expect(first.status == .pending, "the first empty look does not end the send")
        let op = try #require(try h.store.operation(receipt.sendOperationID))
        #expect(op.status == .failed && op.lastErrorCode == "sent_copy_missing")
        #expect(try h.store.sendProgress(receipt.sendOperationID).emptyLooks == tries)
        #expect(await h.gmail.callCount(.sendDraft) == tries)
        #expect(try await h.sentOnGmail().count == 1)
        #expect(try h.draft(id).state == .failed)
    }

    @Test func unconfirmedChecksSlowDownButNeverResend() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: h.gmail)
        let id = try h.newDraft()
        try await h.upload(id, drainer: drainer)
        await h.gmail.resetAccounting()
        await h.gmail.ambiguousFailureAfterCommit(.sendDraft)
        await h.gmail.afterNext(.sendDraft) { gmail in
            gmail.failNext(.getDraft, with: .badRequest(reason: "failedPrecondition", message: "synthetic refusal"),
                           count: 10_000)
        }
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        await drainer.drainOnce()
        let end = h.clock.now.addingTimeInterval(86_400)
        var passes = 0
        while h.clock.now < end, passes < 1_000, let wake = try h.store.nextWakeTime(account: h.account) {
            guard wake < end else { break }
            h.instant.advance(by: .seconds(max(0, wake.timeIntervalSince(h.clock.now)) + 0.01))
            await drainer.drainOnce()
            passes += 1
        }
        let checks = await h.gmail.callCount(.getDraft)
        #expect(checks <= 80, "a failing check is spaced out, not repeated every 30 s")
        #expect(checks > 24, "the op keeps checking through the day")
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        let op = try #require(try h.store.operation(receipt.sendOperationID))
        #expect(op.status == .pending && op.attempts == 1)
        #expect(try h.draft(id).state == .sending)
        #expect(try await h.sentOnGmail().count == 1)
    }

    @Test func recheckDelayStartsAtThirtySecondsGrowsWithAgeAndIsCapped() {
        let created = Date(timeIntervalSince1970: 1_790_000_000)
        func delay(after seconds: TimeInterval) -> TimeInterval {
            SendPipeline.recheckDelay(createdAt: created, now: created.addingTimeInterval(seconds))
        }
        #expect(delay(after: -60) == 30)
        #expect(delay(after: 1) == 30)
        #expect(delay(after: 120) == 30)
        #expect(delay(after: 600) == 150)
        #expect(delay(after: 7_200) == 1_800)
        #expect(delay(after: 86_400) == 1_800)
    }

    @Test func theMessageIDKnownBeforeBuildingMatchesTheBuiltMessage() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let draft = try h.draft(try h.newDraft())
        let context = DrainContext(account: h.account, store: h.store, api: h.gmail, clock: h.clock)
        let built = try await context.message(for: draft)
        let account = try h.store.accounts().first { $0.id == h.account }
        #expect(DraftMessage.messageID(for: draft, account: account) == built.messageID)
    }

    @Test func aSavedDraftSendsFromGmailEvenWhenItsLocalAttachmentFileIsGone() async throws {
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
        let saved = try await h.upload(id, drainer: drainer)
        #expect(!saved.isDirty)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("a.pdf"))
        await h.gmail.resetAccounting()

        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        let report = await drainer.drainOnce()

        #expect(report.succeeded == 1 && report.failed == 0)
        #expect(try h.store.operation(receipt.sendOperationID)?.status == .succeeded)
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        #expect(await h.gmail.callCount(.updateDraft) == 0)
        #expect(try h.draft(id).state == .sent)
        #expect(try await h.sentOnGmail().count == 1)
        #expect(h.uploads().count == 1 && h.uploads()[0].raw.contains(pdf.base64EncodedString()),
                "Gmail's copy carried the bytes from the one upload, and sending did not upload again")
    }

    @Test func invalidRecipientFailsTheDraftAndReopensIt() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let id = try h.newDraft()
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        await h.gmail.failNext(.sendDraft, with: .badRequest(reason: "invalidArgument", message: "Invalid To header"))
        h.advancePast(receipt)
        let report = await drainer.drainOnce()
        #expect(report.failed == 1)
        let draft = try h.draft(id)
        #expect(draft.state == .failed && draft.lastError == "Invalid To header")
        #expect(try h.store.operation(receipt.sendOperationID)?.lastErrorCode == "bad_request")
        #expect(events.sendFailures.map(\.0) == [id] && events.failedOperations.isEmpty)
        #expect(try await h.sentOnGmail().isEmpty)
        _ = try h.store.updateDraft(id, content: DraftContent(to: [EmailAddress(email: "carol@example.com")], cc: [], bcc: [],
                                                              subject: "Synthetic draft", bodyHTML: "<p>Fixed</p>",
                                                              attachments: []), expectedVersion: nil)
        let again = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(again)
        await drainer.drainOnce()
        #expect(try await h.sentOnGmail().count == 1)
        #expect(await h.gmail.callCount(.updateDraft) == 1)
    }

    @Test func aDraftConsumedBetweenTheCheckAndTheSendCountsAsSent() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let probe = ProbeGmail(h.gmail)
        let drainer = h.drainer(api: probe, events: events)
        let draft = try h.newDraft()
        let gmailID = try #require(try await h.upload(draft, drainer: drainer).gmailDraftID).rawValue
        await h.gmail.failNext(.sendDraft, with: .transport(.timedOut))
        let receipt = try h.store.send(draft, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        #expect(await drainer.drainOnce().retried == 1)
        h.instant.advance(by: .seconds(SendPipeline.settleDelay))
        let gate = probe.pauseNext(.sendDraft)
        let pass = Task { await drainer.drainOnce() }
        try await eventually("send #2 held after the existence check") { gate.reached }
        _ = try await h.gmail.sendDraft(id: gmailID)
        gate.open()
        let report = await pass.value
        #expect(report.succeeded == 1 && report.failed == 0)
        #expect(try h.draft(draft).state == .sent)
        #expect(try await h.sentOnGmail().count == 1)
        #expect(events.sent.map(\.0) == [draft] && events.sendFailures.isEmpty)
        #expect(try h.store.operation(receipt.sendOperationID)?.status == .succeeded)
    }

    @Test func aDraftSentElsewhereInsideTheWindowCountsAsSentNotAsFailed() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let draft = try h.newDraft()
        let gmailID = try #require(try await h.upload(draft, drainer: drainer).gmailDraftID).rawValue
        let receipt = try h.store.send(draft, undoWindow: .seconds(10), origin: .app)
        _ = try await h.gmail.sendDraft(id: gmailID)
        h.advancePast(receipt)
        #expect(await drainer.drainOnce().succeeded == 1)
        #expect(try h.draft(draft).state == .sent)
        #expect(try await h.sentOnGmail().count == 1)
        #expect(events.sent.map(\.0) == [draft] && events.sendFailures.isEmpty)
        #expect(await h.gmail.callCount(.sendDraft) == 1, "the check before sending found it gone; no send was tried")
    }

    @Test func aDraftDeletedElsewhereIsNotSentAndReopensForTheUser() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let id = try h.newDraft()
        let uploaded = try await h.upload(id, drainer: drainer)
        let receipt = try h.store.send(id, undoWindow: .seconds(10), origin: .app)
        try await h.gmail.deleteDraft(id: try #require(uploaded.gmailDraftID).rawValue)
        h.advancePast(receipt)
        await drainer.drainOnce()
        let failed = try h.draft(id)
        #expect(failed.state == .failed && failed.content.subject == "Synthetic draft")
        #expect(failed.lastError == MailStore.gmailDraftGoneSendError)
        #expect(failed.gmailDraftID == uploaded.gmailDraftID && failed.gmailMessageID == uploaded.gmailMessageID,
                "the dead Gmail ids are kept for the next look")
        #expect(events.sendFailures.map(\.0) == [id])
        #expect(try await h.sentOnGmail().isEmpty)

        try await h.syncer.refreshDrafts()
        let kept = try h.draft(id)
        #expect(kept.state == .failed && kept.gmailDraftID == uploaded.gmailDraftID,
                "the drafts sweep keeps the text and ids of a failed send")

        let again = try h.store.send(id, undoWindow: .zero, origin: .app)
        #expect(again.upsertOperationID == nil, "the send looks for a sent copy before saving the Gmail draft again")
        h.advancePast(again)
        await drainer.drainOnce()
        #expect(try h.draft(id).state == .sent)
        #expect(await h.gmail.callCount(.createDraft) == 2, "the Gmail draft was created again once")
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        let sent = try await h.sentOnGmail()
        #expect(sent.count == 1)
        #expect(lines(try await h.rawOnGmail(try #require(sent.first)), startingWith: "subject:") == ["Subject: Synthetic draft"])
    }

    @Test func aSendThatTimedOutWhileGmailStillListsTheDraftIsNeverSentAgain() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let probe = ProbeGmail(h.gmail)
        let drainer = h.drainer(api: probe, events: events)
        let id = try h.newDraft()
        try await h.upload(id, drainer: drainer)
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        await h.gmail.ambiguousFailureAfterCommit(.sendDraft)
        probe.keepListingNextSentDraft(looks: 2)
        h.advancePast(receipt)
        #expect(await drainer.drainOnce().retried == 1)
        #expect(try await h.sentOnGmail().count == 1, "Gmail sent it; only the answer was lost")
        let op = try #require(try h.store.operation(receipt.sendOperationID))
        #expect(op.status == .pending && op.attempts == 1)

        h.instant.advance(by: OperationDrainer.backoff(attempts: 0))
        #expect(await drainer.drainOnce().claimed == 0, "a draft Gmail still lists is not trusted at once")
        h.instant.advance(by: .seconds(SendPipeline.settleDelay))
        #expect(await drainer.drainOnce().succeeded == 1)

        #expect(await h.gmail.callCount(.sendDraft) == 1, "the sent copy was found before any second drafts.send")
        #expect(try await h.sentOnGmail().count == 1)
        #expect(try h.draft(id).state == .sent)
        #expect(events.sent.map(\.0) == [id] && events.sendFailures.isEmpty)
    }

    @Test func aDraftEditedElsewhereSinceItWasSavedIsHeldNotSent() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let id = try h.newDraft()
        let gmailDraftID = try #require(try await h.upload(id, drainer: drainer).gmailDraftID).rawValue
        _ = try await h.gmail.updateDraft(id: gmailDraftID,
                                          rawRFC822: rawDraft(subject: "Edited on the phone", to: "bob@example.com",
                                                              body: "Synthetic phone edit", headers: [:]),
                                          threadID: nil)
        await h.gmail.resetAccounting()

        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        #expect(await drainer.drainOnce().failed == 1)

        #expect(await h.gmail.callCount(.updateDraft) == 0, "the edit made elsewhere is not overwritten")
        #expect(await h.gmail.callCount(.sendDraft) == 0, "text nobody here has seen is not sent")
        let held = try h.draft(id)
        #expect(held.state == .failed && held.lastError == MailStore.remoteChangedSendError)
        #expect(try h.store.operation(receipt.sendOperationID)?.lastErrorCode == "remote_changed")
        #expect(events.sendFailures.map(\.0) == [id])
        #expect(try await h.sentOnGmail().isEmpty)
        let onGmail = try await h.gmail.getDraft(id: gmailDraftID, format: .metadata)
        #expect(SendPipeline.header("Subject", of: onGmail) == "Edited on the phone")

        try await h.syncer.refreshDrafts()
        let refreshed = try h.draft(id)
        #expect(refreshed.content.subject == "Edited on the phone")
        #expect(refreshed.state == .failed && refreshed.lastError == MailStore.remoteChangedSendError,
                "still held until the user sends it again")

        let again = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(again)
        await drainer.drainOnce()
        #expect(try h.draft(id).state == .sent)
        let sent = try #require(try await h.sentOnGmail().first)
        #expect(lines(try await h.rawOnGmail(sent), startingWith: "subject:") == ["Subject: Edited on the phone"])
    }

    @Test func aDraftSavedAnHourAgoGoesOutDatedWhenItIsSent() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let probe = ProbeGmail(h.gmail)
        let drainer = h.drainer(api: probe)
        let id = try h.newDraft()
        try await h.upload(id, drainer: drainer)
        let savedAt = h.clock.now
        h.instant.advance(by: .seconds(3_600))
        await h.gmail.resetAccounting()

        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        #expect(await drainer.drainOnce().succeeded == 1)

        func date(_ raw: String) -> Date? {
            lines(raw, startingWith: "date:").first
                .flatMap { MIMEDate.parse($0.dropFirst(5).trimmingCharacters(in: .whitespaces)) }
        }
        let upload = try #require(probe.lastUploadBeforeSend)
        let stamped = try #require(date(upload))
        #expect(abs(stamped.timeIntervalSince(h.clock.now)) < 5, "Date is the time of sending")
        #expect(stamped.timeIntervalSince(savedAt) > 3_000)
        #expect(await h.gmail.callCount(.updateDraft) == 1)
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        let sent = try #require(try await h.sentOnGmail().first)
        let delivered = try await h.rawOnGmail(sent)
        #expect(date(delivered) == stamped)
        #expect(lines(delivered, startingWith: "message-id:") == lines(upload, startingWith: "message-id:"))
        #expect(try h.draft(id).state == .sent)
    }

    @Test func bccReachesGmailButNoRecipientCopy() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: try h.client)
        let id = try h.newDraft(to: ["bob@example.com"], cc: ["carol@example.com"], bcc: ["dave@example.com"])
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        await drainer.drainOnce()
        let upload = try #require(h.uploads().first)
        #expect(lines(upload.raw, startingWith: "bcc:") == ["Bcc: dave@example.com"])
        let deliveries = await h.gmail.deliveries()
        #expect(Set(deliveries.map(\.recipient)) == ["bob@example.com", "carol@example.com", "dave@example.com"])
        for delivery in deliveries {
            #expect(lines(String(decoding: delivery.raw, as: UTF8.self), startingWith: "bcc:").isEmpty)
        }
        let sent = try #require(try await h.sentOnGmail().first)
        #expect(lines(try await h.rawOnGmail(sent), startingWith: "bcc:").count == 1)
    }

    @Test func aReplyGoesIntoItsThreadWithThreadingHeaders() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: h.gmail)
        let thread = h.threads[0]
        let original = try #require(await h.gmail.messageIDs(inThread: thread).first)
        let originalID = "<\(original)@fake.openhuman.invalid>"
        let id = try h.newDraft(subject: "Re: Seeded thread 0", headers: ["In-Reply-To": originalID, "References": originalID],
                                mode: .reply, replyTo: GmailMessageID(original))
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        await drainer.drainOnce()
        let sent = try #require(try await h.sentOnGmail().first)
        #expect(await h.gmail.messageIDs(inThread: thread).contains(sent))
        let raw = try await h.rawOnGmail(sent)
        #expect(lines(raw, startingWith: "in-reply-to:") == ["In-Reply-To: \(originalID)"])
        #expect(lines(raw, startingWith: "references:") == ["References: \(originalID)"])
        #expect(try h.draft(id).thread?.gmailThreadID.rawValue == thread)
        #expect(try h.store.thread(try h.ref(thread))?.messageCount == 2)
    }

    @Test func stoppingMidSendRecordsTheAttemptAndTheNextOwnerChecksFirst() async throws {
        let clock = TestClock(now: Date())
        let h = try await WriteHarness(clock: clock)
        let id = try h.newDraft()
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        await h.gmail.latency(.sendDraft, .seconds(5))
        let first = h.drainer(api: h.gmail)
        clock.advance(to: receipt.sendAfter.addingTimeInterval(1))
        let pass = Task { await first.drainOnce() }
        try await eventually("send in flight") {
            let calls = await h.gmail.callCount(.sendDraft)
            return calls == 1 && clock.sleeperCount == 1
        }
        pass.cancel()
        _ = await pass.value
        let op = try #require(try h.store.operation(receipt.sendOperationID))
        #expect(op.status == .pending && op.attempts == 1)
        await h.gmail.latency(.sendDraft, .zero)
        let next = h.drainer(api: h.gmail)
        #expect(await next.drainOnce().released == 1)
        #expect(await h.gmail.callCount(.sendDraft) == 1, "an interrupted send is not tried again before the wait")
        clock.advance(to: clock.now.addingTimeInterval(SendPipeline.settleDelay))
        #expect(await next.drainOnce().succeeded == 1)
        #expect(try await h.sentOnGmail().count == 1)
        #expect(await h.gmail.callCount(.sendDraft) == 2)
        #expect(await h.gmail.callCount(.getDraft) == 2, "one look before the first send, one before the next")
    }

    @Test(.timeLimit(.minutes(1))) func aSendCancelledAfterGmailSentItIsConfirmedNotSentAgain() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let probe = ProbeGmail(h.gmail)
        let drainer = h.drainer(api: probe, events: events)
        let id = try h.newDraft()
        try await h.upload(id, drainer: drainer)
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        let hold = probe.holdAfterCommit(.sendDraft)
        let pass = Task { await drainer.drainOnce() }
        await hold.arrival()

        pass.cancel()
        let cut = await pass.value

        #expect(hold.wasCancelled && cut.retried == 1 && cut.failed == 0)
        let interrupted = try #require(try h.store.operation(receipt.sendOperationID))
        #expect(interrupted.status == .pending && interrupted.attempts == 1)
        #expect(interrupted.lastErrorCode == "send_interrupted")
        #expect(try h.draft(id).state == .sending)
        #expect(try await h.sentOnGmail().count == 1, "Gmail sent it before the answer was lost")
        #expect(await drainer.drainOnce().released == 1, "nothing is looked at or sent again before the wait")
        h.instant.advance(by: .seconds(SendPipeline.settleDelay))

        let resumed = await drainer.drainOnce()

        #expect(resumed.succeeded == 1 && resumed.failed == 0)
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        #expect(try h.draft(id).state == .sent)
        #expect(try await h.sentOnGmail().count == 1)
        #expect(events.sent.map(\.0) == [id] && events.sendFailures.isEmpty)
        #expect(try h.store.operation(receipt.sendOperationID)?.status == .succeeded)
    }
}
