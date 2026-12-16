import Foundation
import MailActions
import MailFakes
import MailModel
import OpenHumanCore
import Testing
@testable import MailFeatures

/// A draft the person discarded, deleted or rescheduled stays claimed from the send-later scheduler until the store
/// has the change, and a send never goes out after Discard or a successful Undo.
@MainActor
@Suite(.serialized) struct ScheduledHoldDiscardTests {
    private func fixture() -> (ComposeFixture, OpenDraftRegistry) {
        let f = ComposeFixture()
        let registry = OpenDraftRegistry()
        f.compose.openDrafts = registry
        return (f, registry)
    }

    private func drafts(_ f: ComposeFixture) async -> [DraftSummary] {
        do { for try await rows in f.store.drafts(ComposeFixture.work, review: false) { return rows } } catch {}
        return []
    }

    private func scheduledDraft(_ f: ComposeFixture) async throws -> DraftSummary {
        try #require(await drafts(f).first { $0.status == .scheduled && $0.source == .user && $0.thread != nil })
    }

    private func replyDraft(_ f: ComposeFixture) async throws -> DraftSummary {
        try #require(await drafts(f).first { $0.source == .user && $0.status == .editing && $0.mode == .reply && $0.thread != nil })
    }

    // The draft's composer, docked under its conversation
    private func openDocked(_ f: ComposeFixture, _ draft: DraftSummary) async throws -> ComposeSession {
        let thread = try #require(draft.thread)
        f.router.open(thread)
        await soon { f.router.reader?.thread == thread && f.router.reader?.state == .loaded }
        let session = try #require(await f.compose.openDraft(draft.id).value)
        #expect(session.placement == .docked(thread))
        return session
    }

    @Test func discardingAnOpenScheduledDraftKeepsItFromTheSchedulerUntilTheDiscardIsStored() async throws {
        let (f, registry) = fixture()
        await f.loaded()
        let draft = try await scheduledDraft(f)
        let session = try await openDocked(f, draft)
        await soon { registry.isOpen(draft.id) }

        #expect(await f.run(.discardDraft, in: session))
        #expect(f.compose.windowSession == nil && !session.isOpen)
        #expect(registry.isOpen(draft.id), "still claimed while the discard can be undone")
        await f.toast("Discarded draft")
        #expect(!f.recorder.calls.contains("discardDraft"), "nothing is stored inside the window")

        #expect(await f.run(.undo))
        await soon { f.compose.windowSession === session }
        #expect(registry.isOpen(draft.id), "the reopened composer has it")

        #expect(await f.run(.discardDraft, in: session))
        #expect(registry.isOpen(draft.id))
        f.discardGate.release()
        await soon { f.recorder.calls.contains("discardDraft") }
        await f.compose.settle()
        #expect(await f.draftRow(draft.id) == nil)
        #expect(!registry.isOpen(draft.id), "let go once the discard is stored, with nothing left over from the undo")
        #expect(!f.recorder.calls.contains("send") && f.store.sentMessages.isEmpty)
    }

    @Test func deleteInDraftsKeepsADockedScheduledDraftFromTheSchedulerThroughTheWindow() async throws {
        let (f, registry) = fixture()
        await f.loaded()
        let draft = try await scheduledDraft(f)
        let thread = try #require(draft.thread)
        let session = try await openDocked(f, draft)
        await soon { registry.isOpen(draft.id) }

        f.compose.deleteDrafts(in: [thread], applyLocally: { {} })
        #expect(f.compose.windowSession == nil && !session.isOpen)
        #expect(registry.isOpen(draft.id), "still claimed while the delete can be undone")
        await f.toast("Deleted draft")
        #expect(await f.run(.undo))
        await soon { f.compose.windowSession === session }
        #expect(registry.isOpen(draft.id))

        f.compose.deleteDrafts(in: [thread], applyLocally: { {} })
        #expect(registry.isOpen(draft.id))
        f.discardGate.release()
        await soon { f.recorder.calls.contains("discardDrafts") }
        await f.compose.settle()
        #expect(await f.draftRow(draft.id) == nil)
        #expect(!registry.isOpen(draft.id))
        #expect(!f.recorder.calls.contains("send") && f.store.sentMessages.isEmpty)
    }

    @Test func deleteInDraftsAlsoKeepsAScheduledDraftWithNoComposerFromTheScheduler() async throws {
        let (f, registry) = fixture()
        await f.loaded()
        let draft = try await scheduledDraft(f)
        let thread = try #require(draft.thread)
        #expect(!registry.isOpen(draft.id))

        f.compose.deleteDrafts(in: [thread], applyLocally: { {} })
        await soon { registry.isOpen(draft.id) }
        await f.toast("Deleted draft")
        #expect(await f.run(.undo))
        #expect(!registry.isOpen(draft.id), "undo lets it go again")
        #expect(await f.draftRow(draft.id)?.status == .scheduled)

        f.compose.deleteDrafts(in: [thread], applyLocally: { {} })
        await soon { registry.isOpen(draft.id) }
        f.discardGate.release()
        await soon { f.recorder.calls.contains("discardDrafts") }
        await f.compose.settle()
        #expect(await f.draftRow(draft.id) == nil)
        #expect(!registry.isOpen(draft.id))
    }

    @Test func reschedulingFromTheComposerKeepsTheDraftClaimedUntilTheNewTimeIsStored() async throws {
        let (f, registry) = fixture()
        await f.loaded()
        let draft = try await scheduledDraft(f)
        let session = try await openDocked(f, draft)
        await soon { registry.isOpen(draft.id) }
        let checkpoint = Checkpoint()
        f.recorder.holdSchedules(at: checkpoint)
        let later = fixedNow.addingTimeInterval(3 * 86_400)

        let rescheduling = Task { await f.compose.schedule(session, at: later) }
        await checkpoint.arrived()
        #expect(!session.isOpen)
        #expect(registry.isOpen(draft.id), "the old time can't fire while the new one is being stored")
        checkpoint.release()
        await rescheduling.value
        #expect(!registry.isOpen(draft.id))
        #expect(await f.draftRow(draft.id)?.sendAt == ScheduleStamp.floorToMinute(later))
        #expect(!f.recorder.calls.contains("send"))
    }

    @Test func deleteInDraftsTakesAPoppedOutComposerWithItAndUndoBringsItsTextBack() async throws {
        let (f, registry) = fixture()
        await f.loaded()
        let draft = try await replyDraft(f)
        let thread = try #require(draft.thread)
        let session = try await openDocked(f, draft)
        f.compose.popOut(session)
        #expect(session.placement == .window)
        session.updateBody(doc("Typed in the window"))

        f.compose.deleteDrafts(in: [thread], applyLocally: { {} })
        #expect(!session.isOpen && !f.compose.sessions.contains { $0 === session },
                "the window goes with its draft instead of losing its text when the draft is deleted under it")
        #expect(registry.isOpen(draft.id))
        await f.toast("Deleted draft")
        #expect(await f.run(.undo))
        await soon { session.isOpen && f.compose.sessions.contains { $0 === session } }
        #expect(session.placement == .window && session.plainText.contains("Typed in the window"))
        #expect(await f.draftRow(draft.id) != nil)
        #expect(!f.recorder.calls.contains("discardDrafts"))
        #expect(!f.postedToasts.contains { $0.hasPrefix("This draft was sent or deleted") })
    }

    @Test func discardWhileTheSendIsSavingSendsNothing() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let checkpoint = Checkpoint()
        f.recorder.holdCreates(at: checkpoint)
        let session = try #require(f.compose.openNew(placement: .modal))
        session.to.text = "dana@acme.example,"
        session.updateBody(doc("Not meant to go"))

        guard case .started(let sending) = f.compose.send(session) else {
            Issue.record("expected the send to start")
            return
        }
        await checkpoint.arrived()
        #expect(await f.run(.discardDraft, in: session))
        checkpoint.release()
        await sending.value
        #expect(!f.recorder.calls.contains("send"), "the discard pressed while the send was saving wins")
        #expect(f.compose.heldSendCount == 0 && f.store.heldSendCount == 0)

        f.discardGate.release()
        await f.compose.settle()
        #expect(f.recorder.calls.contains("discardDraft"))
        #expect(!f.postedToasts.contains { $0.hasPrefix("Couldn't discard") })
        #expect(f.store.sentMessages.isEmpty)
    }

    @Test func undoRightAfterTheUndoWindowEndsStillCancelsTheSend() async throws {
        let f = ComposeFixture()
        await f.loaded()
        #expect(await f.run(.reply))
        let session = try #require(f.compose.windowSession)
        await session.settle()
        let key = try #require(session.draftKey)
        session.updateBody(doc("Second thoughts"))
        #expect(await f.run(.send, in: session))
        await f.toast("Reply sent.")

        // The window's timer fires; the store has not handed the send to Gmail yet
        f.heldGate.release()
        await soon { f.compose.heldSendCount == 0 }
        #expect(f.store.heldSendCount == 1)

        #expect(await f.run(.undo))
        await soon { f.compose.windowSession === session }
        #expect(f.recorder.calls.contains("cancelSend") && f.store.heldSendCount == 0)
        #expect(await f.draftRow(key)?.status == .editing)
        #expect(session.plainText.contains("Second thoughts"))
        await f.compose.settle()
        #expect(f.store.sentMessages.isEmpty, "the Undo the person saw succeed really stopped the send")
        #expect(!f.postedToasts.contains { $0.hasPrefix("Couldn't send") })
    }
}
