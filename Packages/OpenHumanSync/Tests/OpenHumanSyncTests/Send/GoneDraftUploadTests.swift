import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailTesting
import OpenHumanStore
import SQLite3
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
        try await h.gmail.deleteDraft(id: try #require(uploaded.gmailDraftID).rawValue)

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
        #expect(await h.gmail.callCount(.sendDraft) == 0)
        #expect(try await h.sentOnGmail().isEmpty)
    }

    // Gmail's own client sent the scheduled draft before the edit made here was uploaded. Created in Gmail again, it would
    // be back in Drafts everywhere and could be sent twice; it stays here with the edits, failed with a warning
    @Test func aDraftEditedHereWhoseScheduledGmailCopyWasSentElsewhereIsKeptHereNotCreatedAgain() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let (id, _, uploaded) = try await scheduledAndUploaded(h, drainer: drainer)
        let gmailDraft = try #require(uploaded.gmailDraftID).rawValue
        let copy = await h.gmail.sendDraftFromGmailClient(id: gmailDraft, date: h.clock.now.addingTimeInterval(60))
        #expect(copy != nil)

        _ = try h.store.updateDraft(id, content: MarkerAndScheduleTests.content("Edited here"), expectedVersion: nil)
        let save = try h.store.saveDraftRemotely(id)
        await drainer.drainOnce()

        let status = try h.store.operation(save)?.status
        #expect(status == .cancelled)
        let held = try h.draft(id)
        #expect(held.state == .failed && held.sendAt == nil && !held.isDirty)
        #expect(held.lastError == MailStore.mayHaveBeenSentElsewhereError)
        #expect(held.content.bodyHTML == "<p>Edited here</p>", "the edits are kept")
        #expect(held.extraHeaders[OHGmailLabels.sendAtHeader] == nil)
        #expect(await h.gmail.callCount(.createDraft) == 1, "the Gmail draft was not created again")
        let drafts = try await h.gmailDraftIDs()
        #expect(drafts.isEmpty)
        #expect(events.sendFailures.map(\.1) == [MailStore.mayHaveBeenSentElsewhereError])
        #expect(throws: StoreError.self) { _ = try h.store.send(id, undoWindow: .zero, origin: .scheduler) }
        #expect(await h.gmail.callCount(.sendDraft) == 0)
        let sent = try await h.sentOnGmail()
        #expect(sent == [copy].compactMap { $0 })

        try await h.syncer.refreshDrafts()
        let kept = try h.draft(id)
        #expect(kept.state == .failed && kept.lastError == MailStore.mayHaveBeenSentElsewhereError,
                "the drafts sweep keeps the text")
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

    // Kept as a failed draft after only its schedule changed and its Gmail copy was gone
    private func keptAfterSentElsewhere(_ h: WriteHarness, _ drainer: OperationDrainer)
        async throws -> (id: DraftID, due: Date, uploaded: DraftListItem) {
        let (id, due, uploaded) = try await scheduledAndUploaded(h, drainer: drainer)
        try await sentElsewhere(h, uploaded)
        try h.store.cancelScheduledSend(id)
        try h.store.scheduleSend(id, at: due)
        await drainer.drainOnce()
        let kept = try h.draft(id)
        #expect(kept.state == .failed && kept.lastError == MailStore.gmailDraftGoneSendError)
        return (id, due, uploaded)
    }

    @Test func aDraftsRefreshDuringTheUploadsGoneAnswerLeavesNoScheduledCopyInGmail() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let probe = ProbeGmail(h.gmail)
        let drainer = h.drainer(api: probe, events: events)
        let (id, _, uploaded) = try await scheduledAndUploaded(h, drainer: drainer)
        try await h.gmail.deleteDraft(id: try #require(uploaded.gmailDraftID).rawValue)
        _ = try h.store.updateDraft(id, content: MarkerAndScheduleTests.content("Edited here"), expectedVersion: nil)
        _ = try h.store.saveDraftRemotely(id)

        // The upload has built its copy, schedule included, and waits for Gmail while a drafts refresh runs
        let gate = probe.pauseNext(.updateDraft)
        let pass = Task { await drainer.drainOnce() }
        try await eventually("upload held before Gmail answers") { gate.reached }
        let syncer = AccountSyncer(account: h.account, store: h.store, api: h.gmail, clock: h.clock,
                                   emit: { events.append($0) })
        try await syncer.refreshDrafts()
        let swept = try h.draft(id)
        #expect(swept.state == .editing && swept.sendAt == nil && swept.gmailDraftID == nil && swept.isDirty)
        gate.open()
        await pass.value
        await drainer.drainOnce()

        let after = try h.draft(id)
        #expect(after.state == .editing && after.sendAt == nil && !after.isDirty)
        #expect(after.extraHeaders[OHGmailLabels.sendAtHeader] == nil)
        #expect(after.content.bodyHTML == "<p>Edited here</p>")
        let gmailDraft = try #require(after.gmailDraftID)
        #expect(try await h.gmailDraftIDs() == [gmailDraft.rawValue])
        let message = try #require(after.gmailMessageID).rawValue
        let raw = try await h.rawOnGmail(message)
        #expect(raw.contains("Edited here"))
        #expect(lines(raw, startingWith: "x-openhuman-send-at").isEmpty, "the stale copy with its schedule was not uploaded")
        let labels = await h.labelNames(ofMessage: message)
        #expect(!labels.contains { DraftMessage.isMarkerLabel($0) })
        #expect(await h.gmail.callCount(.createDraft) == 2)
        #expect(events.sendFailures.map(\.0) == [id], "the refresh that stopped the schedule said so, once")
        #expect(events.sendFailures.map(\.1) == [MailStore.goneDraftUnscheduledError])
        #expect(try h.ops([.pending]).isEmpty)
        #expect(throws: StoreError.self) { _ = try h.store.send(id, undoWindow: .zero, origin: .scheduler) }
        #expect(await h.gmail.callCount(.sendDraft) == 0)
        #expect(try await h.sentOnGmail().isEmpty)
    }

    @Test func aDraftsRefreshThatClearsAScheduleQueuesItsUpload() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let (id, _, uploaded) = try await scheduledAndUploaded(h, drainer: drainer)
        try await sentElsewhere(h, uploaded)
        _ = try h.store.updateDraft(id, content: MarkerAndScheduleTests.content("Edited here"), expectedVersion: nil)
        #expect(try h.ops([.pending]).isEmpty, "the edit alone queues nothing")

        let syncer = AccountSyncer(account: h.account, store: h.store, api: h.gmail, clock: h.clock,
                                   emit: { events.append($0) })
        try await syncer.refreshDrafts()
        #expect(try h.ops([.pending]).count == 1, "the cleared schedule is uploaded")
        #expect(events.sendFailures.map(\.1) == [MailStore.goneDraftUnscheduledError])
        await drainer.drainOnce()

        let after = try h.draft(id)
        #expect(after.state == .editing && !after.isDirty)
        let message = try #require(after.gmailMessageID).rawValue
        let raw = try await h.rawOnGmail(message)
        #expect(lines(raw, startingWith: "x-openhuman-send-at").isEmpty)
        #expect(events.sendFailures.count == 1)
        #expect(await h.gmail.callCount(.sendDraft) == 1)
    }

    @Test func aDraftsRefreshThatKeepsAScheduledDraftSaysSo() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let (id, due, uploaded) = try await scheduledAndUploaded(h, drainer: drainer)
        try await sentElsewhere(h, uploaded)
        try h.store.cancelScheduledSend(id)
        try h.store.scheduleSend(id, at: due)

        let syncer = AccountSyncer(account: h.account, store: h.store, api: h.gmail, clock: h.clock,
                                   emit: { events.append($0) })
        try await syncer.refreshDrafts()
        #expect(events.sendFailures.map(\.0) == [id])
        #expect(events.sendFailures.map(\.1) == [MailStore.gmailDraftGoneSendError])
        await drainer.drainOnce()
        try await syncer.refreshDrafts()
        #expect(events.sendFailures.count == 1, "reported once")
        try await expectKeptNotSent(h, id, uploaded: uploaded)
    }

    @Test func aKeptDraftScheduledAgainIsCreatedAgainWithItsNewSchedule() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let (id, due, uploaded) = try await keptAfterSentElsewhere(h, drainer)
        #expect(events.sendFailures.count == 1)

        try h.store.scheduleSend(id, at: due.addingTimeInterval(3_600))
        await drainer.drainOnce()

        let rescheduled = try h.draft(id)
        #expect(rescheduled.state == .scheduled && !rescheduled.isDirty && rescheduled.lastError == nil)
        #expect(rescheduled.extraHeaders[OHGmailLabels.sendAtHeader] != nil)
        let gmailDraft = try #require(rescheduled.gmailDraftID)
        #expect(gmailDraft != uploaded.gmailDraftID)
        #expect(try await h.gmailDraftIDs() == [gmailDraft.rawValue])
        let message = try #require(rescheduled.gmailMessageID).rawValue
        let raw = try await h.rawOnGmail(message)
        #expect(!lines(raw, startingWith: "x-openhuman-send-at").isEmpty, "the new copy carries the schedule just chosen")
        let labels = await h.labelNames(ofMessage: message)
        #expect(labels.contains { DraftMessage.isMarkerLabel($0) })
        #expect(await h.gmail.callCount(.createDraft) == 2)
        #expect(events.sendFailures.count == 1, "no second notice that it is gone")
        #expect(try h.ops([.pending]).isEmpty)
        #expect(await h.gmail.callCount(.sendDraft) == 1)
        #expect(try await h.sentOnGmail().count == 1)

        try await h.syncer.refreshDrafts()
        #expect(try h.draft(id).state == .scheduled, "the drafts sweep sees the new copy")
    }

    @Test func savingAKeptDraftUnchangedCreatesItAgainOnceWithoutALoop() async throws {
        let h = try await WriteHarness(clock: sendClock())
        let events = EventLog()
        let drainer = h.drainer(api: h.gmail, events: events)
        let (id, _, uploaded) = try await keptAfterSentElsewhere(h, drainer)
        let kept = try h.draft(id)

        _ = try h.store.updateDraft(id, content: kept.content, expectedVersion: nil)
        _ = try h.store.saveDraftRemotely(id)
        await drainer.drainOnce()

        let saved = try h.draft(id)
        #expect(saved.state == .editing && !saved.isDirty && saved.lastError == nil && saved.sendAt == nil)
        let gmailDraft = try #require(saved.gmailDraftID)
        #expect(gmailDraft != uploaded.gmailDraftID)
        #expect(try await h.gmailDraftIDs() == [gmailDraft.rawValue])
        let raw = try await h.rawOnGmail(try #require(saved.gmailMessageID).rawValue)
        #expect(lines(raw, startingWith: "x-openhuman-send-at").isEmpty)
        #expect(events.sendFailures.count == 1, "no second notice that it is gone")

        _ = try h.store.updateDraft(id, content: saved.content, expectedVersion: nil)
        _ = try h.store.saveDraftRemotely(id)
        await drainer.drainOnce()
        let again = try h.draft(id)
        #expect(again.state == .editing && !again.isDirty && again.gmailDraftID == gmailDraft)
        #expect(await h.gmail.callCount(.createDraft) == 2)
        #expect(events.sendFailures.count == 1)
        #expect(await h.gmail.callCount(.sendDraft) == 1)
    }

    // Read from a second connection: the store does not expose the digest it keeps for a gone draft
    private func syncedDigest(_ h: WriteHarness, _ id: DraftID) throws -> String? {
        let path = StoreLocation(directory: try #require(h.temporary).url).databaseURL.path
        var handle: OpaquePointer?
        defer { sqlite3_close_v2(handle) }
        #expect(sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        sqlite3_busy_timeout(handle, 5_000)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = "SELECT synced_digest FROM drafts WHERE draft_uuid = '\(id.rawValue)'"
        #expect(sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK)
        #expect(sqlite3_step(statement) == SQLITE_ROW)
        return sqlite3_column_text(statement, 0).map { String(cString: $0) }
    }

    @Test func aKeptDraftRescheduledWhileItsNewCopyIsCreatedIsNeverCreatedAgainWithItsSchedule() async throws {
        let h = try await WriteHarness(clock: sendClock(), onDisk: true)
        let events = EventLog()
        let probe = ProbeGmail(h.gmail)
        let drainer = h.drainer(api: probe, events: events)
        let (id, due, _) = try await keptAfterSentElsewhere(h, drainer)
        #expect(events.sendFailures.count == 1)

        // The kept draft is scheduled again and its new copy is created; it is rescheduled before Gmail answers
        try h.store.scheduleSend(id, at: due.addingTimeInterval(3_600))
        let gate = probe.holdAnswer(.createDraft)
        let pass = Task { await drainer.drainOnce(limit: 1) }
        try await eventually("create held before Gmail answers") { gate.reached }
        try h.store.scheduleSend(id, at: due.addingTimeInterval(7_200))
        gate.open()
        await pass.value

        let partial = try h.draft(id)
        #expect(partial.state == .scheduled && partial.isDirty, "the reschedule is not uploaded yet")
        let created = try #require(partial.gmailDraftID)
        #expect(try syncedDigest(h, id) == nil, "the upload that landed used up the acknowledgement")

        // That copy is sent or deleted elsewhere before the reschedule is uploaded
        try await h.gmail.deleteDraft(id: created.rawValue)
        await drainer.drainOnce()

        let after = try h.draft(id)
        #expect(after.state == .editing && after.sendAt == nil && !after.isDirty)
        #expect(after.lastError == MailStore.goneDraftUnscheduledError)
        let message = try #require(after.gmailMessageID).rawValue
        let raw = try await h.rawOnGmail(message)
        #expect(lines(raw, startingWith: "x-openhuman-send-at").isEmpty, "the new copy carries no schedule")
        #expect(events.sendFailures.map(\.1) == [MailStore.gmailDraftGoneSendError, MailStore.goneDraftUnscheduledError],
                "one notice for this copy")
        #expect(throws: StoreError.self) { _ = try h.store.send(id, undoWindow: .zero, origin: .scheduler) }
        #expect(await h.gmail.callCount(.sendDraft) == 1)
    }
}
