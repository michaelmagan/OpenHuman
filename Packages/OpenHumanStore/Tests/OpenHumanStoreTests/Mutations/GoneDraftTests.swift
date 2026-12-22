import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Testing
@testable import OpenHumanStore

@Suite struct GoneDraftTests {
    private let due = Date().addingTimeInterval(86_400)

    @Test func theFirstLocalChangeRecordsTheSyncedTextAndLaterOnesKeepIt() throws {
        let f = try MutationFixture()
        let id = try f.syncedDraft()
        #expect(try f.draftRow(id)["synced_digest"] as String? == nil)
        let synced = MailStore.contentDigest(try #require(try f.store.draft(id)).content)
        try f.store.scheduleSend(id, at: due)
        #expect(try f.draftRow(id)["synced_digest"] as String? == synced)
        _ = try f.store.updateDraft(id, content: MutationFixture.content(body: "<p>Edited</p>"), expectedVersion: nil)
        #expect(try f.draftRow(id)["synced_digest"] as String? == synced, "a dirty row keeps the synced digest")

        _ = try f.store.saveDraftRemotely(id)
        try f.drain()
        let edited = MailStore.contentDigest(try #require(try f.store.draft(id)).content)
        #expect(edited != synced)
        try f.store.cancelScheduledSend(id)
        #expect(try f.draftRow(id)["synced_digest"] as String? == edited)
    }

    @Test func aScheduleOnlyChangeIsKeptAsAGoneDraftWithoutItsSchedule() throws {
        let f = try MutationFixture()
        let id = try f.syncedDraft()
        try f.store.scheduleSend(id, at: due)
        try f.drain()
        try f.store.cancelScheduledSend(id)
        try f.store.scheduleSend(id, at: due)

        #expect(try f.store.settleGoneGmailDraft(id) == .kept(stoppedASend: true))
        let row = try f.draftRow(id)
        #expect(row["state"] as String == "failed" && row["send_at"] as Int64? == nil)
        #expect(row["last_error"] as String? == MailStore.gmailDraftGoneSendError)
        #expect(row["local_version"] as Int == row["synced_version"] as Int)
        #expect(row["gmail_draft_id"] as String? != nil, "the dead ids stay for the sent-copy look")
        #expect(!(row["extra_headers_json"] as String).contains(OHGmailLabels.sendAtHeader))
        #expect(try f.ops([.pending]).isEmpty, "the queued upload is cancelled")
        #expect(throws: StoreError.self) { _ = try f.store.send(id, undoWindow: .zero, origin: .scheduler) }
    }

    private func setThread(_ f: MutationFixture, _ id: DraftID, _ thread: String) throws {
        try f.store.write { db in
            try db.execute(sql: "UPDATE drafts SET gmail_thread_id = ? WHERE draft_uuid = ?", arguments: [thread, id.rawValue])
        }
    }

    @Test func aGoneCopyStaysOnTheRowAndEverySendLooksInItsThread() throws {
        let f = try MutationFixture()
        let id = try f.syncedDraft()
        try setThread(f, id, "t-gone")
        let recordedSeen = try f.draftRow(id)["gmail_seen_at"] as Int64?
        let recorded = try #require(recordedSeen, "an upload that landed records when the Gmail copy existed")
        // The time is this Mac's clock, so it is taken earlier: 5 minutes in all with SentElsewhere's margin
        let seen = recorded - MailStore.localClockAllowanceMillis
        _ = try f.store.updateDraft(id, content: MutationFixture.content(body: "<p>Edited</p>"), expectedVersion: nil)

        let settled = try f.store.settleGoneGmailDraft(id)
        #expect(settled == .recreate(unscheduled: false))
        let check = try f.store.goneDraftCheck(id)
        #expect(check?.copies == [GoneDraftCheck.Copy(threadID: "t-gone", seenAt: seen, looked: false)])
        let settledAgain = try f.store.settleGoneGmailDraft(id)
        #expect(settledAgain == .recreate(unscheduled: false))
        let retried = try f.store.goneDraftCheck(id)
        #expect(retried == check, "the same gone copy settled again is recorded once")
        try f.store.markGoneDraftLooked(id)
        let looked = try f.store.goneDraftCheck(id)
        #expect(looked?.unlooked.copies.isEmpty == true)

        // Created again, in a thread of its own; a send later still looks in the gone copy's thread
        _ = try f.store.saveDraftRemotely(id)
        try f.drain()
        try setThread(f, id, "t-new")
        let receipt = try f.store.send(id, undoWindow: .zero, origin: .app)
        let progress = try f.store.sendProgress(receipt.sendOperationID)
        #expect(progress.looksForSentElsewhere && !progress.recreateGoneDraft)
        #expect(progress.elsewhereThreadIDs == ["t-gone"] && !progress.elsewhereThreadUnknown)
        #expect(progress.draftSeenAt == MailStore.storeDate(millis: seen), "the gone copy's time, not the new copy's")
    }

    // An upload's hold may arrive while the compose window is open, unseen: the next Send looks again, it does not
    // count as the user's confirmation. Only a send's own warning does (see SentElsewhereTests)
    @Test func aDraftHeldByAnUploadKeepsItsEditsAndItsNextSendLooksAgain() throws {
        let f = try MutationFixture()
        let id = try f.syncedDraft()
        try setThread(f, id, "t-gone")
        _ = try f.store.updateDraft(id, content: MutationFixture.content(body: "<p>Edited</p>"), expectedVersion: nil)
        _ = try f.store.saveDraftRemotely(id)
        let settled = try f.store.settleGoneGmailDraft(id)
        #expect(settled == .recreate(unscheduled: false))

        let held = try f.store.holdGoneDraftAsSentElsewhere(id)
        #expect(held)
        let row = try f.draftRow(id)
        #expect(row["state"] as String == "failed")
        #expect(row["last_error"] as String? == MailStore.heldAsSentElsewhereError)
        #expect(row["local_version"] as Int == row["synced_version"] as Int)
        #expect(row["body_html"] as String == "<p>Edited</p>")
        let pending = try f.ops([.pending])
        #expect(pending.isEmpty, "the queued upload is cancelled")
        let check = try f.store.goneDraftCheck(id)
        #expect(check?.unlooked.copies.isEmpty == true)

        let looked = try f.store.send(id, undoWindow: .zero, origin: .app)
        let first = try f.store.sendProgress(looked.sendOperationID)
        #expect(!first.sentElsewhereConfirmed && first.recreateGoneDraft && first.looksForSentElsewhere)
        #expect(first.elsewhereThreadIDs == ["t-gone"])
        let cancelled = try f.store.cancelSend(looked)
        #expect(cancelled)

        // An edit after the warning asks again
        _ = try f.store.updateDraft(id, content: MutationFixture.content(body: "<p>Edited again</p>"), expectedVersion: nil)
        let again = try f.store.send(id, undoWindow: .zero, origin: .app)
        let second = try f.store.sendProgress(again.sendOperationID)
        #expect(!second.sentElsewhereConfirmed && second.looksForSentElsewhere)
        #expect(second.elsewhereThreadIDs == ["t-gone"])
    }

    @Test func anEditedScheduledDraftLosesItsScheduleAndIsCreatedAgain() throws {
        let f = try MutationFixture()
        let id = try f.syncedDraft()
        try f.store.scheduleSend(id, at: due)
        try f.drain()
        _ = try f.store.updateDraft(id, content: MutationFixture.content(body: "<p>Edited</p>"), expectedVersion: nil)

        #expect(try f.store.settleGoneGmailDraft(id) == .recreate(unscheduled: true))
        let row = try f.draftRow(id)
        #expect(row["state"] as String == "editing" && row["send_at"] as Int64? == nil)
        #expect(row["last_error"] as String? == MailStore.goneDraftUnscheduledError)
        #expect(row["body_html"] as String == "<p>Edited</p>")
        #expect((row["local_version"] as Int) > (row["synced_version"] as Int))
    }

    @Test func anEditedUnscheduledDraftIsCreatedAgainUntouched() throws {
        let f = try MutationFixture()
        let id = try f.syncedDraft()
        _ = try f.store.updateDraft(id, content: MutationFixture.content(body: "<p>Edited</p>"), expectedVersion: nil)
        let before = try f.draftRow(id)
        #expect(try f.store.settleGoneGmailDraft(id) == .recreate(unscheduled: false))
        let after = try f.draftRow(id)
        #expect(after["local_version"] as Int == before["local_version"] as Int)
        #expect(after["last_error"] as String? == nil)
    }

    @Test func aCleanOrNeverSyncedDraftIsLeftToTheCaller() throws {
        let f = try MutationFixture()
        let clean = try f.syncedDraft()
        #expect(try f.store.settleGoneGmailDraft(clean) == .notDirty)
        let fresh = try f.newDraft()
        #expect(try f.store.settleGoneGmailDraft(fresh) == .recreate(unscheduled: false),
                "with no synced digest the text counts as edited")
        #expect(try f.store.settleGoneGmailDraft(DraftID("missing")) == .notDirty)
    }

    @Test func aGoneDraftKeptAfterAFailedSendIsNotDiscardedByALaterUpload() throws {
        let f = try MutationFixture()
        let id = try f.syncedDraft()
        try f.store.scheduleSend(id, at: due)
        try f.drain()
        try f.store.cancelScheduledSend(id)
        try f.store.scheduleSend(id, at: due)
        #expect(try f.store.settleGoneGmailDraft(id) == .kept(stoppedASend: true))
        let op = try f.store.saveDraftRemotely(id)
        _ = try f.claim()
        try f.store.fail(op, code: MailStore.deletedElsewhere, message: "the draft was deleted elsewhere", retryAt: nil)
        #expect(try f.draftRow(id)["state"] as String == "failed")
    }

    @Test func aKeptDraftChangedAgainIsCreatedAgainWithWhatTheUserChose() throws {
        let f = try MutationFixture()
        let id = try f.syncedDraft()
        try f.store.scheduleSend(id, at: due)
        try f.drain()
        try f.store.cancelScheduledSend(id)
        try f.store.scheduleSend(id, at: due)
        #expect(try f.store.settleGoneGmailDraft(id) == .kept(stoppedASend: true))

        try f.store.scheduleSend(id, at: due.addingTimeInterval(3_600))
        #expect(try f.draftRow(id)["synced_digest"] as String? == DraftRow.goneAcknowledgedDigest)
        #expect(try f.store.settleGoneGmailDraft(id) == .recreate(unscheduled: false),
                "the user was told it is gone and scheduled it anyway")
        let row = try f.draftRow(id)
        #expect(row["state"] as String == "scheduled" && row["last_error"] as String? == nil)
        #expect((row["extra_headers_json"] as String).contains(OHGmailLabels.sendAtHeader))
        #expect((row["local_version"] as Int) > (row["synced_version"] as Int))
    }

    @Test func aKeptDraftSavedUnchangedIsCreatedAgainAsAPlainDraft() throws {
        let f = try MutationFixture()
        let id = try f.syncedDraft()
        try f.store.scheduleSend(id, at: due)
        try f.drain()
        try f.store.cancelScheduledSend(id)
        try f.store.scheduleSend(id, at: due)
        #expect(try f.store.settleGoneGmailDraft(id) == .kept(stoppedASend: true))
        let content = try #require(try f.store.draft(id)).content

        _ = try f.store.updateDraft(id, content: content, expectedVersion: nil)
        #expect(try f.store.settleGoneGmailDraft(id) == .recreate(unscheduled: false))
        let row = try f.draftRow(id)
        #expect(row["state"] as String == "editing" && row["last_error"] as String? == nil)
    }

    private func keptAfterScheduleOnlyChange(_ f: MutationFixture) throws -> DraftID {
        let id = try f.syncedDraft()
        try f.store.scheduleSend(id, at: due)
        try f.drain()
        try f.store.cancelScheduledSend(id)
        try f.store.scheduleSend(id, at: due)
        #expect(try f.store.settleGoneGmailDraft(id) == .kept(stoppedASend: true))
        return id
    }

    @Test func anUploadThatLandsWhileTheDraftChangedAgainEndsTheGoneAcknowledgement() throws {
        let f = try MutationFixture()
        let id = try keptAfterScheduleOnlyChange(f)
        try f.store.scheduleSend(id, at: due.addingTimeInterval(3_600))
        #expect(try f.draftRow(id)["synced_digest"] as String? == DraftRow.goneAcknowledgedDigest)
        let claimed = try f.claim()
        let first = try #require(claimed.first { op in
            if case .upsertDraft = op.payload { return true }
            return false
        })
        for op in claimed where op.id != first.id { try f.store.complete(op.id, outcome: try f.outcome(for: op)) }

        try f.store.scheduleSend(id, at: due.addingTimeInterval(7_200))
        try f.store.complete(first.id, outcome: try f.outcome(for: first))
        let row = try f.draftRow(id)
        #expect((row["local_version"] as Int) > (row["synced_version"] as Int), "the later reschedule is not synced yet")
        #expect(row["synced_digest"] as String? == nil)
        #expect(try f.store.settleGoneGmailDraft(id) == .recreate(unscheduled: true),
                "a copy gone after an upload landed is never created again with its schedule")
        let after = try f.draftRow(id)
        #expect(after["state"] as String == "editing" && after["send_at"] as Int64? == nil)
        #expect(after["last_error"] as String? == MailStore.goneDraftUnscheduledError)
    }

    @Test func sendingAKeptDraftSavedAgainStillLooksForTheCopySentElsewhere() throws {
        let f = try MutationFixture()
        let id = try keptAfterScheduleOnlyChange(f)
        let dead = try #require(try f.draftRow(id)["gmail_message_id"] as String?)
        let content = try #require(try f.store.draft(id)).content
        _ = try f.store.updateDraft(id, content: content, expectedVersion: nil)
        let saved = try f.draftRow(id)
        #expect(saved["last_error"] as String? == nil)
        #expect(saved["synced_digest"] as String? == DraftRow.goneAcknowledgedDigest)

        let receipt = try f.store.send(id, undoWindow: .seconds(10), origin: .app)
        let progress = try f.store.sendProgress(receipt.sendOperationID)
        #expect(progress.recreateGoneDraft)
        #expect(progress.priorGmailMessageIDs.contains(dead), "the dead copy's message is looked for among sent mail")
    }
}
