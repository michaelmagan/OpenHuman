import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanSync

@Suite struct MarkerAndScheduleTests {
    static let agentHeaders = ["X-OpenHuman-Origin": "cli"]

    static func content(_ text: String) -> DraftContent {
        DraftContent(to: [EmailAddress(email: "bob@example.com")], cc: [], bcc: [], subject: "Synthetic draft",
                     bodyHTML: "<p>\(text)</p>", attachments: [])
    }

    static func agentDraftOnGmail(_ h: WriteHarness, origin: String = "cli") async throws -> (id: DraftID, message: String) {
        let agent = await h.gmail.addUserLabel(OHGmailLabels.agent)
        let raw = rawDraft(subject: "Synthetic draft", to: "bob@example.com", body: "Synthetic body",
                           headers: ["X-OpenHuman-Origin": origin])
        let remote = try await h.gmail.createDraft(rawRFC822: raw, threadID: nil)
        let message = try #require(remote.message?.id)
        await h.gmail.modifyLabels(messageID: message, add: [agent])
        try await h.syncer.refreshLabels()
        try await h.syncer.refreshDrafts()
        let id = try #require(try h.store.draft(account: h.account, gmailDraftID: GmailDraftID(remote.id))?.id)
        return (id, message)
    }

    static func agentDraft(_ h: WriteHarness, drainer: OperationDrainer, imported: Bool,
                           origin: DraftOrigin = .cli) async throws -> DraftID {
        if imported { return try await agentDraftOnGmail(h, origin: origin.rawValue).id }
        let id = try h.newDraft(origin: origin, review: .pending, headers: ["X-OpenHuman-Origin": origin.rawValue])
        try await h.upload(id, drainer: drainer)
        return id
    }

    @Test func anAgentDraftKeepsItsMarkersUntilTheUserSendsItAndNoRecipientSeesThem() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: try h.client)
        let id = try h.newDraft(origin: .cli, review: .pending, headers: Self.agentHeaders)
        var draft = try await h.upload(id, drainer: drainer)
        let first = try #require(draft.gmailMessageID)
        #expect(lines(h.uploads()[0].raw, startingWith: "x-openhuman-origin:") == ["X-OpenHuman-Origin: cli"])
        #expect(await h.labelNames(ofMessage: first.rawValue).contains(OHGmailLabels.agent))

        _ = try h.store.updateAgentDraft(id, content: Self.content("Second take"), agentNote: "again")
        draft = try await h.upload(id, drainer: drainer)
        let second = try #require(draft.gmailMessageID)
        #expect(second != first && draft.reviewState == .pending)
        #expect(await h.labelNames(ofMessage: second.rawValue).contains(OHGmailLabels.agent))
        #expect(lines(try await h.rawOnGmail(second.rawValue), startingWith: "x-openhuman-origin:") == ["X-OpenHuman-Origin: cli"])
        #expect(await h.gmail.labelIDs(ofMessage: first.rawValue) == nil)
        #expect(await h.gmail.callCount(.sendDraft) == 0)

        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        await drainer.drainOnce()
        let requests = h.wire.requests
        let sendAt = try #require(requests.firstIndex { $0.url.path() == "/gmail/v1/users/me/drafts/send" })
        let finalUpload = try #require(requests[..<sendAt].last { $0.url.path().hasPrefix("/upload/gmail/v1/users/me/drafts") })
        #expect(finalUpload.method == "PUT")
        #expect(lines(String(decoding: finalUpload.body ?? Data(), as: UTF8.self), startingWith: "x-openhuman-").isEmpty)
        let deliveries = await h.gmail.deliveries()
        #expect(!deliveries.isEmpty)
        for delivery in deliveries {
            #expect(lines(String(decoding: delivery.raw, as: UTF8.self), startingWith: "x-openhuman-").isEmpty)
        }
        let sent = try #require(try await h.sentOnGmail().first)
        #expect(!(await h.labelNames(ofMessage: sent)).contains(OHGmailLabels.agent))
        #expect(lines(try await h.rawOnGmail(sent), startingWith: "x-openhuman-").isEmpty)
        draft = try h.draft(id)
        #expect(draft.state == .sent && draft.origin == .cli)
        #expect(draft.extraHeaders["X-OpenHuman-Origin"] == "cli")
    }

    @Test func aMarkedDraftFromAnotherInstallKeepsItsMarkersUntilTheUserSendsIt() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: try h.client)
        let (id, first) = try await Self.agentDraftOnGmail(h)
        var draft = try h.draft(id)
        #expect(draft.origin == .cli && draft.reviewState == .pending)
        #expect(draft.gmailMessageID?.rawValue == first)
        #expect(lines(try await h.rawOnGmail(first), startingWith: "x-openhuman-origin:") == ["X-OpenHuman-Origin: cli"])
        #expect(await h.labelNames(ofMessage: first).contains(OHGmailLabels.agent))

        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        await drainer.drainOnce()
        let requests = h.wire.requests
        let sendAt = try #require(requests.firstIndex { $0.url.path() == "/gmail/v1/users/me/drafts/send" })
        let finalUpload = try #require(requests[..<sendAt].last { $0.url.path().hasPrefix("/upload/gmail/v1/users/me/drafts") })
        #expect(finalUpload.method == "PUT")
        #expect(lines(String(decoding: finalUpload.body ?? Data(), as: UTF8.self), startingWith: "x-openhuman-").isEmpty)
        let deliveries = await h.gmail.deliveries()
        #expect(!deliveries.isEmpty)
        for delivery in deliveries {
            #expect(lines(String(decoding: delivery.raw, as: UTF8.self), startingWith: "x-openhuman-").isEmpty)
        }
        let sent = try #require(try await h.sentOnGmail().first)
        #expect(!(await h.labelNames(ofMessage: sent)).contains(OHGmailLabels.agent))
        #expect(lines(try await h.rawOnGmail(sent), startingWith: "x-openhuman-").isEmpty)
        draft = try h.draft(id)
        #expect(draft.state == .sent && draft.origin == .cli)
        #expect(draft.extraHeaders["X-OpenHuman-Origin"] == "cli")
    }

    @Test func anAgentRewriteAfterApprovalGoesBackToReviewMarkedAndOnlyTheAppSendsIt() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: try h.client)
        let id = try h.newDraft(origin: .cli, review: .pending, headers: Self.agentHeaders)
        let first = try #require(try await h.upload(id, drainer: drainer).gmailMessageID).rawValue

        try h.store.setReviewState(id, .approved)
        let approved = try #require(try h.ops([.pending]).first { $0.kind == .upsertDraft })
        #expect(approved.origin == .app)
        _ = try h.store.updateAgentDraft(id, content: Self.content("Rewritten after approval"), agentNote: "again")
        #expect(try h.store.saveDraftRemotely(id) == approved.id)
        #expect(try h.store.operation(approved.id)?.origin == .app)
        await drainer.drainOnce()
        #expect(try h.ops([.pending, .inFlight, .failed]).isEmpty)

        let draft = try h.draft(id)
        #expect(draft.reviewState == .pending && !draft.isDirty)
        #expect(draft.content.bodyHTML.contains("Rewritten after approval"))
        let second = try #require(draft.gmailMessageID).rawValue
        #expect(second != first)
        #expect(lines(try await h.rawOnGmail(second), startingWith: "x-openhuman-origin:") == ["X-OpenHuman-Origin: cli"])
        #expect(await h.labelNames(ofMessage: second).contains(OHGmailLabels.agent))
        #expect(try h.store.reviewQueue(account: h.account).map(\.id) == [id])

        #expect(throws: StoreError.self) { _ = try h.store.send(id, undoWindow: .zero, origin: .cli) }
        #expect(throws: StoreError.self) { _ = try h.store.send(id, undoWindow: .zero, origin: .agent) }
        #expect(throws: StoreError.self) { try h.store.scheduleSend(id, at: Date().addingTimeInterval(86_400)) }
        #expect(try h.ops([.pending]).isEmpty)
        #expect(await h.gmail.callCount(.sendDraft) == 0)
        #expect(try await h.sentOnGmail().isEmpty)

        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        #expect(try h.draft(id).reviewState == .approved)
        h.advancePast(receipt)
        await drainer.drainOnce()
        #expect(try h.store.operation(receipt.sendOperationID)?.status == .succeeded)
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        let sent = try #require(try await h.sentOnGmail().first)
        #expect(lines(try await h.rawOnGmail(sent), startingWith: "x-openhuman-").isEmpty)
        #expect(!(await h.labelNames(ofMessage: sent)).contains(OHGmailLabels.agent))
    }

    @Test(arguments: [false, true])
    func anAmbiguousStripStillSendsOnceAndCleanly(imported: Bool) async throws {
        let h = try await WriteHarness(clock: sendClock())
        let probe = ProbeGmail(h.gmail)
        let drainer = h.drainer(api: probe)
        let id = try await Self.agentDraft(h, drainer: drainer, imported: imported)
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        await h.gmail.ambiguousFailureAfterCommit(.updateDraft)
        h.advancePast(receipt)
        #expect(await drainer.drainOnce().retried == 1)
        #expect(await h.gmail.callCount(.sendDraft) == 0)
        h.instant.advance(by: OperationDrainer.backoff(attempts: 0))
        await drainer.drainOnce()
        #expect(try await h.sentOnGmail().count == 1)
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        let finalUpload = try #require(probe.lastUploadBeforeSend)
        #expect(lines(finalUpload, startingWith: "x-openhuman-").isEmpty)
        for delivery in await h.gmail.deliveries() {
            #expect(lines(String(decoding: delivery.raw, as: UTF8.self), startingWith: "x-openhuman-").isEmpty)
        }
        let sent = try #require(try await h.sentOnGmail().first)
        #expect(!(await h.labelNames(ofMessage: sent)).contains(OHGmailLabels.agent))
        #expect(try h.draft(id).origin == .cli && h.draft(id).state == .sent)
    }

    @Test(arguments: [false, true])
    func approvingAnAgentDraftDropsBothMarkersOnTheNextUpload(imported: Bool) async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: h.gmail)
        let id = try await Self.agentDraft(h, drainer: drainer, imported: imported, origin: .agent)
        let first = try #require(try h.draft(id).gmailMessageID).rawValue
        #expect(try h.draft(id).origin == .agent && h.draft(id).reviewState == .pending)
        #expect(await h.labelNames(ofMessage: first).contains(OHGmailLabels.agent))
        #expect(lines(try await h.rawOnGmail(first), startingWith: "x-openhuman-origin:") == ["X-OpenHuman-Origin: agent"])
        try h.store.setReviewState(id, .approved)
        await drainer.drainOnce()
        let draft = try h.draft(id)
        let message = try #require(draft.gmailMessageID)
        #expect(!(await h.labelNames(ofMessage: message.rawValue)).contains(OHGmailLabels.agent))
        #expect(lines(try await h.rawOnGmail(message.rawValue), startingWith: "x-openhuman-").isEmpty)
        #expect(try h.ops([.pending, .inFlight, .failed]).isEmpty)
    }

    @Test(arguments: [false, true])
    func anAgentDraftWithALocalAttachmentStillRebuildsBeforeSending(fileRemoved: Bool) async throws {
        let h = try await WriteHarness(clock: sendClock(), onDisk: true)
        defer { try? FileManager.default.removeItem(at: h.store.location.directory) }
        let drainer = h.drainer(api: try h.client)
        let pdf = Data("%PDF-1.4 synthetic agent attachment".utf8)
        let id = try h.newDraft(origin: .cli, review: .pending, headers: Self.agentHeaders)
        let folder = h.store.location.draftsDirectory.appendingPathComponent(id.rawValue, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try pdf.write(to: folder.appendingPathComponent("a.pdf"))
        let attachment = DraftAttachment(localPath: "Drafts/\(id.rawValue)/a.pdf", filename: "synthetic.pdf",
                                         mimeType: "application/pdf", size: pdf.count, isInline: false)
        var content = Self.content("With attachment")
        content.attachments = [attachment]
        _ = try h.store.updateAgentDraft(id, content: content, agentNote: "attached")
        try await h.upload(id, drainer: drainer)
        if fileRemoved { try FileManager.default.removeItem(at: folder.appendingPathComponent("a.pdf")) }
        await h.gmail.resetAccounting()

        let receipt = try h.store.send(id, undoWindow: .zero, origin: .app)
        h.advancePast(receipt)
        await drainer.drainOnce()

        let op = try #require(try h.store.operation(receipt.sendOperationID))
        if fileRemoved {
            #expect(op.status == .failed && op.lastErrorCode == "attachment_missing")
            #expect(await h.gmail.callCount(.updateDraft) == 0)
            #expect(await h.gmail.callCount(.sendDraft) == 0)
            #expect(try await h.sentOnGmail().isEmpty)
        } else {
            #expect(op.status == .succeeded)
            #expect(await h.gmail.callCount(.updateDraft) == 1)
            #expect(await h.gmail.callCount(.sendDraft) == 1)
            #expect(try await h.sentOnGmail().count == 1)
            let raw = try #require(h.uploads().last).raw
            #expect(h.uploads().count == 2 && raw.contains(pdf.base64EncodedString()))
            #expect(lines(raw, startingWith: "x-openhuman-").isEmpty)
        }
    }

    @Test func aScheduledDraftCarriesTheHeaderAndHiddenStampAndARescheduleSwapsIt() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: h.gmail)
        let id = try h.newDraft()
        let t1 = ScheduleStamp.floorToMinute(Date().addingTimeInterval(86_400))
        try h.store.scheduleSend(id, at: t1)
        await drainer.drainOnce()
        var draft = try h.draft(id)
        #expect(draft.state == .scheduled && !draft.isDirty)
        let m1 = try #require(draft.gmailMessageID).rawValue
        let stamp1 = ScheduleLabel(kind: .scheduled, due: t1).name
        #expect(await h.labelNames(ofMessage: m1).isSuperset(of: [OHGmailLabels.scheduled, stamp1]))
        #expect(lines(try await h.rawOnGmail(m1), startingWith: "x-openhuman-send-at:")
                == ["X-OpenHuman-Send-At: \(ScheduleStamp.format(t1))"])
        let stampLabel = try await h.gmail.getLabel(id: try #require(await h.gmail.labelID(named: stamp1)))
        #expect(stampLabel.labelListVisibility == "labelHide" && stampLabel.messageListVisibility == "hide")
        let marker = try await h.gmail.getLabel(id: try #require(await h.gmail.labelID(named: OHGmailLabels.scheduled)))
        #expect(marker.labelListVisibility == "labelShow" && marker.messageListVisibility == "hide")

        let t2 = t1.addingTimeInterval(3_600)
        try h.store.scheduleSend(id, at: t2)
        await drainer.drainOnce()
        draft = try h.draft(id)
        let m2 = try #require(draft.gmailMessageID).rawValue
        let labels2 = await h.labelNames(ofMessage: m2)
        #expect(labels2.contains(ScheduleLabel(kind: .scheduled, due: t2).name) && !labels2.contains(stamp1))
        #expect(labels2.contains(OHGmailLabels.scheduled))

        try h.store.cancelScheduledSend(id)
        await drainer.drainOnce()
        draft = try h.draft(id)
        let m3 = try #require(draft.gmailMessageID).rawValue
        #expect(draft.state == .editing)
        #expect(!(await h.labelNames(ofMessage: m3)).contains { DraftMessage.isMarkerLabel($0) })
        #expect(lines(try await h.rawOnGmail(m3), startingWith: "x-openhuman-").isEmpty)
    }

    @Test func aSendLaterSendStripsTheScheduleBeforeSending() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: try h.client)
        let id = try await scheduledDraft(h, drainer: drainer)
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .scheduler)
        h.advancePast(receipt)
        await drainer.drainOnce()
        let sent = try #require(try await h.sentOnGmail().first)
        #expect(try await h.sentOnGmail().count == 1)
        #expect(lines(try await h.rawOnGmail(sent), startingWith: "x-openhuman-").isEmpty)
        #expect(!(await h.labelNames(ofMessage: sent)).contains { DraftMessage.isMarkerLabel($0) })
        for delivery in await h.gmail.deliveries() {
            #expect(lines(String(decoding: delivery.raw, as: UTF8.self), startingWith: "x-openhuman-").isEmpty)
        }
        #expect(try h.draft(id).state == .sent)
    }

    // Send from the composer on a scheduled draft, then Undo: the draft stays a plain draft here and in Gmail, so
    // neither this scheduler nor another install's sends it on its old time
    @Test func anUndoneAppSendOfAScheduledDraftLeavesAPlainDraftHereAndInGmail() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: h.gmail)
        let id = try await scheduledDraft(h, drainer: drainer)
        let receipt = try h.store.send(id, undoWindow: .seconds(10), origin: .app)
        #expect(receipt.upsertOperationID == nil, "the send uploads nothing; its own checks look at Gmail's copy")

        #expect(try h.store.cancelSend(receipt))
        await drainer.drainOnce()
        let draft = try h.draft(id)
        #expect(draft.state == .editing && draft.sendAt == nil && !draft.isDirty)
        let message = try #require(draft.gmailMessageID).rawValue
        #expect(lines(try await h.rawOnGmail(message), startingWith: "x-openhuman-send-at").isEmpty)
        let labels = await h.labelNames(ofMessage: message)
        #expect(!labels.contains { DraftMessage.isMarkerLabel($0) })
        #expect(await h.gmail.callCount(.sendDraft) == 0)
        let later = h.clock.now.addingTimeInterval(3 * 86_400)
        #expect(try h.store.dueItems(account: h.account, now: later).scheduledSendsDue.isEmpty)
    }

    // The app's send of a scheduled draft whose Gmail copy was sent or deleted elsewhere fails as gone. It does not
    // create the draft again and send it
    @Test func anAppSendOfAScheduledDraftWhoseGmailCopyIsGoneFailsAsGone() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let id = try await scheduledDraft(h, drainer: drainer)
        let gmailDraft = try #require(try h.draft(id).gmailDraftID).rawValue
        try await h.gmail.deleteDraft(id: gmailDraft)
        await h.gmail.resetAccounting()

        let receipt = try h.store.send(id, undoWindow: .seconds(10), origin: .app)
        #expect(receipt.upsertOperationID == nil)
        h.advancePast(receipt)
        await drainer.drainOnce()

        #expect(await h.gmail.callCount(.createDraft) == 0)
        #expect(await h.gmail.callCount(.updateDraft) == 0)
        #expect(await h.gmail.callCount(.sendDraft) == 0)
        #expect(try await h.sentOnGmail().isEmpty)
        let failed = try h.draft(id)
        #expect(failed.state == .failed && failed.lastError == MailStore.gmailDraftGoneSendError)
        #expect(events.sendFailures.map(\.0) == [id])
    }

    // The app's send of a scheduled draft edited elsewhere is held, and Gmail keeps the other version
    @Test func anAppSendOfAScheduledDraftEditedElsewhereIsHeldNotOverwritten() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: h.gmail)
        let id = try await scheduledDraft(h, drainer: drainer)
        let gmailDraftID = try #require(try h.draft(id).gmailDraftID).rawValue
        _ = try await h.gmail.updateDraft(id: gmailDraftID,
                                          rawRFC822: rawDraft(subject: "Fixed a typo", to: "bob@example.com",
                                                              body: "Synthetic edit from the phone", headers: [:]),
                                          threadID: nil)
        await h.gmail.resetAccounting()

        let receipt = try h.store.send(id, undoWindow: .seconds(10), origin: .app)
        h.advancePast(receipt)
        await drainer.drainOnce()

        #expect(await h.gmail.callCount(.updateDraft) == 0)
        #expect(await h.gmail.callCount(.sendDraft) == 0)
        #expect(try h.store.operation(receipt.sendOperationID)?.lastErrorCode == "remote_changed")
        let onGmail = try await h.gmail.getDraft(id: gmailDraftID, format: .metadata)
        #expect(SendPipeline.header("Subject", of: onGmail) == "Fixed a typo")
        #expect(try await h.sentOnGmail().isEmpty)
    }

    @Test func aSendLaterDraftAnotherInstallSentFirstIsNeverSentTwice() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let id = try await scheduledDraft(h, drainer: drainer)
        let gmailDraft = try #require(try h.draft(id).gmailDraftID).rawValue
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .scheduler)
        _ = try await h.gmail.sendDraft(id: gmailDraft)
        h.advancePast(receipt)
        await drainer.drainOnce()
        let op = try #require(try h.store.operation(receipt.sendOperationID))
        #expect(op.status == .cancelled && op.lastErrorCode == "target_gone")
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        #expect(try await h.sentOnGmail().count == 1)
        #expect(try h.draft(id).state == .discarded)
        #expect(events.sendFailures.isEmpty && events.failedOperations.isEmpty)
    }

    @Test func aSendLaterDraftSentByAnotherInstallBetweenStripAndSendIsNotSentAgain() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let probe = ProbeGmail(h.gmail)
        let drainer = h.drainer(api: probe)
        let id = try await scheduledDraft(h, drainer: drainer)
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .scheduler)
        probe.afterNextUpdate { gmail, draft in _ = try? await gmail.sendDraft(id: draft.id) }
        h.advancePast(receipt)
        await drainer.drainOnce()
        #expect(try h.store.operation(receipt.sendOperationID)?.lastErrorCode == "target_gone")
        #expect(try await h.sentOnGmail().count == 1)
        #expect(await h.gmail.callCount(.sendDraft) == 2)
    }

    @Test func aScheduledDraftEditedElsewhereBeforeItsTimeIsHeldNotOverwritten() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let id = try await scheduledDraft(h, drainer: drainer)
        let gmailDraftID = try #require(try h.draft(id).gmailDraftID).rawValue
        _ = try await h.gmail.updateDraft(id: gmailDraftID,
                                          rawRFC822: rawDraft(subject: "Fixed a typo", to: "bob@example.com",
                                                              body: "Synthetic edit from the phone", headers: [:]),
                                          threadID: nil)
        await h.gmail.resetAccounting()

        let receipt = try h.store.send(id, undoWindow: .zero, origin: .scheduler)
        h.advancePast(receipt)
        #expect(await drainer.drainOnce().failed == 1)

        #expect(await h.gmail.callCount(.updateDraft) == 0)
        #expect(await h.gmail.callCount(.sendDraft) == 0)
        #expect(try h.store.operation(receipt.sendOperationID)?.lastErrorCode == "remote_changed")
        #expect(events.sendFailures.map(\.0) == [id])
        let onGmail = try await h.gmail.getDraft(id: gmailDraftID, format: .metadata)
        #expect(SendPipeline.header("Subject", of: onGmail) == "Fixed a typo")

        try await h.syncer.refreshDrafts()
        let held = try h.draft(id)
        #expect(held.content.subject == "Fixed a typo")
        #expect(held.state == .failed && held.lastError == MailStore.remoteChangedSendError)
        #expect(try await h.sentOnGmail().isEmpty)
    }

    @Test func aStaleSendLaterOpIsHandedBackToTheRunnerWithoutTouchingGmail() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: h.gmail)
        let id = try await scheduledDraft(h, drainer: drainer)
        let calls = await h.gmail.callLog.count
        let stale = try h.store.send(id, undoWindow: .zero, origin: .scheduler)
        h.instant.advance(by: .seconds(300))
        let report = await drainer.drainOnce()
        #expect(report.cancelled == 1 && report.failed == 0)
        #expect(try h.store.operation(stale.sendOperationID)?.lastErrorCode == "stale_schedule")
        #expect(try h.draft(id).state == .scheduled)
        #expect(await h.gmail.callLog.count == calls)
    }

    @Test func aSchedulerOpQueuedAfterTheDrainersClockMovedAheadIsFresh() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = OperationDrainer(account: h.account, store: h.store, api: h.gmail, clock: h.clock, ownerID: "test-owner")
        let id = try await scheduledDraft(h, drainer: drainer)
        h.instant.advance(by: .seconds(600))
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .scheduler)
        let report = await drainer.drainOnce()
        #expect(report.cancelled == 0 && report.succeeded == 1)
        #expect(try h.store.operation(receipt.sendOperationID)?.status == .succeeded)
        #expect(try await h.sentOnGmail().count == 1)
        #expect(try h.draft(id).state == .sent)
    }

    @Test func aSendLaterOpThatAlreadyStrippedItsMarkersIsNeverStale() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: h.gmail)
        let id = try await scheduledDraft(h, drainer: drainer)
        let receipt = try h.store.send(id, undoWindow: .zero, origin: .scheduler)
        await h.gmail.failNext(.sendDraft, with: .transport(.notConnected))
        h.advancePast(receipt)
        await drainer.drainOnce()
        let op = try #require(try h.store.operation(receipt.sendOperationID))
        #expect(op.status == .pending && op.attempts == 1 && op.lastErrorCode == "released_after_strip")
        h.instant.advance(by: .seconds(300))
        await drainer.drainOnce()
        #expect(try await h.sentOnGmail().count == 1)
        #expect(try h.draft(id).state == .sent)
    }

    @Test func aFiredRemindersInboxMoveIsNeverStale() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: h.gmail)
        let ref = try h.ref(h.threads[0])
        _ = try h.store.apply(.archive([ref]), origin: .app)
        await drainer.drainOnce()
        try h.store.setLocalReminderForTesting(ref, dueAt: h.clock.now, condition: .always)
        let reminder = try #require(try h.store.activeReminders(account: h.account, limit: 10).first)
        let fired = try #require(try h.store.fireReminder(reminder.reminder.id, now: h.clock.now, satisfied: false))
        h.instant.advance(by: .seconds(600))
        #expect(await drainer.drainOnce().succeeded == 1)
        #expect(try h.store.operation(fired.operationIDs[0])?.status == .succeeded)
        #expect((await h.serverLabels(ofThread: h.threads[0])).contains("INBOX"))
    }

    @Test func staleRuleCoversSchedulerOpsOnly() async throws {
        let clock = InstantClock(now: Date())
        let h = try await WriteHarness(clock: clock)
        let drainer = h.drainer(api: h.gmail)
        let old = clock.now.addingTimeInterval(-180)
        func op(_ payload: OperationPayload, _ origin: OperationOrigin, attempts: Int = 0) -> OperationItem {
            OperationItem(id: OperationID(rawValue: 1), accountID: h.account, kind: .modifyLabels, payload: payload,
                          status: .inFlight, attempts: attempts, notBefore: old, nextRetryAt: old, origin: origin,
                          createdAt: old, updatedAt: old)
        }
        let wake = OperationPayload.modifyLabels(ids: [], add: [GmailLabelID("INBOX")], remove: [GmailLabelID("Label_9")],
                                                 addNames: [])
        let reminder = OperationPayload.modifyLabels(ids: [], add: [GmailLabelID("INBOX")], remove: [], addNames: [])
        let send = OperationPayload.sendDraft(draftID: DraftID("d"))
        #expect(await drainer.isStale(op(wake, .scheduler)))
        #expect(await !drainer.isStale(op(wake, .app)))
        #expect(await !drainer.isStale(op(reminder, .scheduler)))
        #expect(await drainer.isStale(op(send, .scheduler)))
        #expect(await !drainer.isStale(op(send, .scheduler, attempts: 1)))
        #expect(await drainer.isStale(op(.createLabel(name: "OpenHuman/Snoozed/20261012T0900Z"), .scheduler)))
        #expect(await !drainer.isStale(op(.createLabel(name: OHGmailLabels.reminderReturned), .scheduler)))
        var fresh = op(wake, .scheduler)
        fresh.createdAt = clock.now.addingTimeInterval(-60)
        #expect(await !drainer.isStale(fresh))
    }

    @Test func aLateSnoozeWakeIsNotCancelledAsStale() async throws {
        let clock = InstantClock(now: Date())
        let h = try await WriteHarness(clock: clock)
        try h.store.upsertLabels([
            LabelUpsert(gmailLabelID: GmailLabelID("Label_marker"), name: "OpenHuman/Snoozed", type: "user"),
            LabelUpsert(gmailLabelID: GmailLabelID("Label_stamp"), name: "OpenHuman/Snoozed/20261012T0900Z", type: "user"),
            LabelUpsert(gmailLabelID: GmailLabelID("Label_user"), name: "Projects", type: "user"),
        ], account: h.account, removeMissing: false)
        _ = try h.store.upsertMessages([
            .fixture("snoozed-m", thread: "snoozed-t", labels: ["Label_marker", "Label_stamp"], history: 9_000),
            .fixture("moved-m", thread: "moved-t", labels: ["Label_user"], history: 9_001),
        ], account: h.account, generation: 1)
        let drainer = h.drainer(api: h.gmail)
        let old = clock.now.addingTimeInterval(-600)
        func op(add: [String], remove: [String], message: String = "snoozed-m") -> OperationItem {
            let payload = OperationPayload.modifyLabels(ids: [GmailMessageID(message)], add: add.map { GmailLabelID($0) },
                                                        remove: remove.map { GmailLabelID($0) }, addNames: [])
            return OperationItem(id: OperationID(rawValue: 1), accountID: h.account, kind: .modifyLabels, payload: payload,
                                 status: .inFlight, attempts: 0, notBefore: old, nextRetryAt: old, origin: .scheduler,
                                 createdAt: old, updatedAt: old)
        }
        let wake = op(add: ["INBOX", "UNREAD"], remove: ["Label_marker", "Label_stamp"])
        let wakeStale = await drainer.isStale(wake)
        #expect(!wakeStale, "a wake keeps going however late it is")
        let clear = op(add: [], remove: ["Label_marker", "Label_stamp"])
        let clearStale = await drainer.isStale(clear)
        #expect(!clearStale)
        let other = op(add: ["INBOX"], remove: ["Label_marker", "Label_user"])
        let otherStale = await drainer.isStale(other)
        #expect(otherStale, "an op that also removes a user label is still re-evaluated")
        let archive = op(add: [], remove: ["INBOX"])
        let archiveStale = await drainer.isStale(archive)
        #expect(archiveStale)
        // Archived or snoozed again on another device: Gmail no longer shows the snooze labels this wake removes
        let overtaken = op(add: ["INBOX", "UNREAD"], remove: ["Label_marker", "Label_stamp"], message: "moved-m")
        let overtakenSuperseded = await drainer.reminderSuperseded(overtaken)
        #expect(overtakenSuperseded, "a late wake does not undo a change made elsewhere")
        let wakeSuperseded = await drainer.reminderSuperseded(wake)
        #expect(!wakeSuperseded)
    }

    private func scheduledDraft(_ h: WriteHarness, drainer: OperationDrainer) async throws -> DraftID {
        let id = try h.newDraft()
        try h.store.scheduleSend(id, at: Date().addingTimeInterval(86_400))
        await drainer.drainOnce()
        let draft = try h.draft(id)
        #expect(draft.state == .scheduled && !draft.isDirty && draft.gmailDraftID != nil)
        return id
    }
}
