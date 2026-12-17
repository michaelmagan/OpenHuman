import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import Testing
@testable import OpenHumanSync

// A scheduled draft another device sent (or deleted) before this Mac synced, then changed here
@Suite struct GoneDraftUploadTests {
    private func scheduledAndUploaded(_ h: WriteHarness, drainer: OperationDrainer)
        async throws -> (id: DraftID, due: Date, uploaded: DraftListItem) {
        let id = try h.newDraft()
        let due = ScheduleStamp.floorToMinute(Date().addingTimeInterval(86_400))
        try h.store.scheduleSend(id, at: due)
        await drainer.drainOnce()
        let uploaded = try h.draft(id)
        #expect(uploaded.state == .scheduled && !uploaded.isDirty)
        return (id, due, uploaded)
    }

    private func sentElsewhere(_ h: WriteHarness, _ draft: DraftListItem) async throws {
        _ = try await h.gmail.sendDraft(id: try #require(draft.gmailDraftID).rawValue)
        #expect(try await h.sentOnGmail().count == 1)
    }

    private func drain(_ h: WriteHarness, _ drainer: OperationDrainer, until op: OperationID) async throws {
        var passes = 0
        while try h.store.operation(op)?.status == .pending, passes < 1_000 {
            await drainer.drainOnce()
            guard try h.store.operation(op)?.status == .pending,
                  let wake = try h.store.nextWakeTime(account: h.account) else { break }
            h.instant.advance(by: .seconds(max(0, wake.timeIntervalSince(h.clock.now)) + 0.01))
            passes += 1
        }
    }

    private func expectKeptNotSent(_ h: WriteHarness, _ id: DraftID, uploaded: DraftListItem) async throws {
        let kept = try h.draft(id)
        #expect(kept.state == .failed && kept.sendAt == nil && !kept.isDirty)
        #expect(kept.lastError == MailStore.gmailDraftGoneSendError)
        #expect(kept.content.subject == "Synthetic draft")
        #expect(kept.gmailDraftID == uploaded.gmailDraftID && kept.gmailMessageID == uploaded.gmailMessageID,
                "the dead Gmail ids stay so sending again first looks for the sent copy")
        #expect(kept.extraHeaders[OHGmailLabels.sendAtHeader] == nil)
        #expect(await h.gmail.callCount(.createDraft) == 1, "the Gmail draft was not created again")
        #expect(try await h.gmailDraftIDs().isEmpty)
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        #expect(try await h.sentOnGmail().count == 1)
        #expect(throws: StoreError.self) { _ = try h.store.send(id, undoWindow: .zero, origin: .scheduler) }
    }

    @Test func cancelScheduleThenUndoAfterAnotherDeviceSentItCreatesAndSendsNothing() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let (id, due, uploaded) = try await scheduledAndUploaded(h, drainer: drainer)
        try await sentElsewhere(h, uploaded)

        try h.store.cancelScheduledSend(id)
        try h.store.scheduleSend(id, at: due)
        let restored = try h.draft(id)
        #expect(restored.state == .scheduled && restored.isDirty)
        await drainer.drainOnce()

        try await expectKeptNotSent(h, id, uploaded: uploaded)
        #expect(events.sendFailures.map(\.0) == [id])
        #expect(events.sendFailures.map(\.1) == [MailStore.gmailDraftGoneSendError])
        #expect(try h.ops([.pending]).isEmpty, "no upload is left to create it again")

        try await h.syncer.refreshDrafts()
        #expect(try h.draft(id).state == .failed, "the drafts sweep keeps the text")
    }

    @Test func rescheduleAfterAnotherDeviceSentItCreatesAndSendsNothing() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let (id, due, uploaded) = try await scheduledAndUploaded(h, drainer: drainer)
        try await sentElsewhere(h, uploaded)

        try h.store.scheduleSend(id, at: due.addingTimeInterval(3_600))
        await drainer.drainOnce()

        try await expectKeptNotSent(h, id, uploaded: uploaded)
        #expect(events.sendFailures.map(\.0) == [id])
    }

    @Test func sendingAgainFindsTheCopyTheOtherDeviceSentAndSendsNothing() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: h.gmail)
        let (id, due, uploaded) = try await scheduledAndUploaded(h, drainer: drainer)
        try await sentElsewhere(h, uploaded)
        try h.store.cancelScheduledSend(id)
        try h.store.scheduleSend(id, at: due)
        await drainer.drainOnce()
        #expect(try h.draft(id).state == .failed)

        let again = try h.store.send(id, undoWindow: .zero, origin: .app)
        #expect(again.upsertOperationID == nil, "the kept draft is synced, so nothing is uploaded first")
        h.advancePast(again)
        try await drain(h, drainer, until: again.sendOperationID)

        #expect(await h.gmail.callCount(.sendDraft) == 1, "only the other device's send")
        #expect(try await h.sentOnGmail().count == 1)
        #expect(await h.gmail.callCount(.createDraft) == 1)
    }

    @Test func sendPressedOnARestoredScheduleWhoseGmailCopyIsGoneSendsNothing() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let (id, due, uploaded) = try await scheduledAndUploaded(h, drainer: drainer)
        try await sentElsewhere(h, uploaded)
        try h.store.cancelScheduledSend(id)
        try h.store.scheduleSend(id, at: due)

        let receipt = try h.store.send(id, undoWindow: .seconds(10), origin: .app)
        #expect(receipt.upsertOperationID != nil)
        await drainer.drainOnce()
        h.advancePast(receipt)
        await drainer.drainOnce()

        try await expectKeptNotSent(h, id, uploaded: uploaded)
        #expect(try h.store.operation(receipt.sendOperationID)?.status == .failed)
        #expect(events.sendFailures.map(\.0).contains(id))
    }

    @Test func aDraftEditedHereWhoseScheduledGmailCopyIsGoneIsCreatedAgainWithoutItsSchedule() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let (id, _, uploaded) = try await scheduledAndUploaded(h, drainer: drainer)
        try await sentElsewhere(h, uploaded)

        _ = try h.store.updateDraft(id, content: MarkerAndScheduleTests.content("Edited here"), expectedVersion: nil)
        #expect(try h.draft(id).state == .scheduled)
        _ = try h.store.saveDraftRemotely(id)
        await drainer.drainOnce()

        let recreated = try h.draft(id)
        #expect(recreated.state == .editing && recreated.sendAt == nil && !recreated.isDirty)
        #expect(recreated.lastError == MailStore.goneDraftUnscheduledError)
        #expect(recreated.content.bodyHTML == "<p>Edited here</p>", "the edits are kept")
        let gmailDraft = try #require(recreated.gmailDraftID)
        #expect(gmailDraft != uploaded.gmailDraftID)
        #expect(try await h.gmailDraftIDs() == [gmailDraft.rawValue])
        let message = try #require(recreated.gmailMessageID).rawValue
        let raw = try await h.rawOnGmail(message)
        #expect(raw.contains("Edited here"))
        #expect(lines(raw, startingWith: "x-openhuman-send-at").isEmpty, "the new copy carries no schedule")
        let labels = await h.labelNames(ofMessage: message)
        #expect(!labels.contains { DraftMessage.isMarkerLabel($0) })
        #expect(events.sendFailures.map(\.0) == [id])
        #expect(events.sendFailures.map(\.1) == [MailStore.goneDraftUnscheduledError])
        #expect(throws: StoreError.self) { _ = try h.store.send(id, undoWindow: .zero, origin: .scheduler) }
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        #expect(try await h.sentOnGmail().count == 1)
    }

    @Test func anEditedUnscheduledDraftWhoseGmailCopyIsGoneIsCreatedAgainQuietly() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let id = try h.newDraft()
        let before = try await h.upload(id, drainer: drainer)
        try await h.gmail.deleteDraft(id: try #require(before.gmailDraftID).rawValue)
        _ = try h.store.updateDraft(id, content: MarkerAndScheduleTests.content("Still mine"), expectedVersion: nil)
        let after = try await h.upload(id, drainer: drainer)
        #expect(after.gmailDraftID != before.gmailDraftID && !after.isDirty)
        #expect(after.state == .editing && after.lastError == nil)
        #expect(events.sendFailures.isEmpty)
    }

    @Test func aScheduleOnlyChangeWhoseGmailCopyIsGoneIsKeptByTheDraftsSweep() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: h.gmail)
        let (id, due, uploaded) = try await scheduledAndUploaded(h, drainer: drainer)
        try await sentElsewhere(h, uploaded)
        try h.store.cancelScheduledSend(id)
        try h.store.scheduleSend(id, at: due)

        // The drafts refresh runs before the queued upload
        try await h.syncer.refreshDrafts()
        let kept = try h.draft(id)
        #expect(kept.state == .failed && kept.lastError == MailStore.gmailDraftGoneSendError)
        #expect(kept.gmailDraftID == uploaded.gmailDraftID, "the sweep keeps the ids rather than clearing them")
        await drainer.drainOnce()

        try await expectKeptNotSent(h, id, uploaded: uploaded)
    }

    @Test func anEditedDraftWhoseIDsTheDraftsSweepClearedIsCreatedAgain() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let drainer = h.drainer(api: h.gmail)
        let id = try h.newDraft()
        let before = try await h.upload(id, drainer: drainer)
        try await h.gmail.deleteDraft(id: try #require(before.gmailDraftID).rawValue)
        _ = try h.store.updateDraft(id, content: MarkerAndScheduleTests.content("Rewritten"), expectedVersion: nil)

        try await h.syncer.refreshDrafts()
        let cleared = try h.draft(id)
        #expect(cleared.gmailDraftID == nil && cleared.state == .editing && cleared.isDirty)
        _ = try h.store.saveDraftRemotely(id)
        await drainer.drainOnce()

        let after = try h.draft(id)
        #expect(after.gmailDraftID != nil && after.gmailDraftID != before.gmailDraftID && !after.isDirty)
        #expect(after.state == .editing && after.lastError == nil)
        #expect(await h.gmail.callCount(.createDraft) == 2)
    }
}
