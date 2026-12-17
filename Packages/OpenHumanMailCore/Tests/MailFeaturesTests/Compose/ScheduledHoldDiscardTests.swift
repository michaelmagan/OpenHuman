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
        await eventuallyAsync { await f.draftRow(draft.id)?.status == .scheduled }
        #expect(await f.draftRow(draft.id)?.sendAt == draft.sendAt, "the schedule taken off for the window is back")

        f.compose.deleteDrafts(in: [thread], applyLocally: { {} })
        await soon { registry.isOpen(draft.id) }
        f.discardGate.release()
        await soon { f.recorder.calls.contains("discardDrafts") }
        await f.compose.settle()
        #expect(await f.draftRow(draft.id) == nil)
        #expect(!registry.isOpen(draft.id))
    }

    // The discard did not go through and the schedule it took off for the window could not go back on: the draft
    // stays without a send time, and the person is told instead of finding a plain draft later
    @Test func aFailedDiscardWhoseScheduleCantGoBackSaysItIsADraftNow() async throws {
        let (f, _) = fixture()
        await f.loaded()
        let draft = try await scheduledDraft(f)
        f.recorder.failDiscards(with: .unavailable("offline"))
        f.recorder.failSchedules(with: .unavailable("offline"))

        let discarding = try #require(f.compose.discardDraft(draft))
        await soon { f.recorder.calls.contains("cancelScheduledSend") }
        f.discardGate.release()
        await discarding.value
        await f.settled()

        await f.posted("Couldn't discard the draft.")
        let text = try #require(f.postedToasts.first { $0.hasPrefix("Couldn't discard the draft.") })
        #expect(text.contains("Its schedule couldn't be put back, so it's a draft now."))
        #expect(f.recorder.calls.contains("scheduleSend"), "putting it back was tried")
        let row = await f.draftRow(draft.id)
        #expect(row != nil && row?.sendAt == nil, "the draft stays, without its send time")
    }

    @Test func aFailedDeleteWhoseScheduleCantGoBackSaysItIsADraftNow() async throws {
        let (f, _) = fixture()
        await f.loaded()
        let draft = try await scheduledDraft(f)
        let thread = try #require(draft.thread)
        f.recorder.failDiscards(with: .unavailable("offline"))
        f.recorder.failSchedules(with: .unavailable("offline"))

        let deleting = f.compose.deleteDrafts(in: [thread], applyLocally: { {} })
        await soon { f.recorder.calls.contains("cancelScheduledSend") }
        f.discardGate.release()
        await deleting.value
        await f.settled()

        await f.posted("Couldn't delete the draft.")
        let text = try #require(f.postedToasts.first { $0.hasPrefix("Couldn't delete the draft.") })
        #expect(text.contains("schedule"))
        #expect(text.contains("draft now") || text.contains("drafts now"))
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

    @Test func discardWhileTheStoreTakesTheSendCancelsItAndDiscards() async throws {
        let f = ComposeFixture()
        await f.loaded()
        #expect(await f.run(.reply))
        let session = try #require(f.compose.windowSession)
        await session.settle()
        let key = try #require(session.draftKey)
        session.updateBody(doc("Not meant to go"))
        let checkpoint = Checkpoint()
        f.recorder.holdSends(at: checkpoint)

        guard case .started(let sending) = f.compose.send(session) else {
            Issue.record("expected the send to start")
            return
        }
        await checkpoint.arrived()
        #expect(f.store.heldSendCount == 1, "the store already has the send")
        #expect(await f.run(.discardDraft, in: session))
        checkpoint.release()
        await sending.value
        #expect(f.recorder.calls.contains("cancelSend"), "the send, still in its undo window, is cancelled")
        #expect(f.store.heldSendCount == 0 && f.compose.heldSendCount == 0)
        #expect(!f.postedToasts.contains { $0.hasPrefix("Reply sent") })

        f.discardGate.release()
        await f.compose.settle()
        #expect(f.recorder.calls.contains("discardDraft"))
        #expect(await f.draftRow(key) == nil)
        #expect(!f.postedToasts.contains { $0.hasPrefix("Couldn't discard") })
        #expect(f.store.sentMessages.isEmpty)
    }

    @Test func aDueSendHeldForItsOpenComposerPostsOneNoticeAndItsSendNowSendsWithAnUndoWindow() async throws {
        let (f, registry) = fixture()
        await f.loaded()
        let draft = try await scheduledDraft(f)
        let session = try await openDocked(f, draft)
        await soon { registry.isOpen(draft.id) }

        f.compose.scheduledSendHeldOpen(draft.id)
        f.compose.scheduledSendHeldOpen(draft.id)
        let waiting = f.env.notices.toasts.filter { $0.message.hasSuffix("It's waiting because its draft is open.") }
        #expect(waiting.count == 1, "one notice for the hold")
        let notice = try #require(waiting.first)
        #expect(notice.message.hasPrefix("Scheduled message to "))
        #expect(notice.actionTitle == "Send now" && notice.secondaryActionTitle == "Show draft")
        #expect(notice.expiresAt == nil, "it stays until acted on or the composer closes")

        await f.env.notices.activate(notice.id)
        await soon { f.compose.heldSendCount == 1 }
        #expect(!session.isOpen)
        #expect(f.store.heldSendCount == 1, "sent through the composer, inside the normal undo window")
        #expect(await f.draftRow(draft.id)?.status == .sending)
    }

    @Test func theHeldOpenNoticeGoesWhenItsComposerCloses() async throws {
        let (f, registry) = fixture()
        await f.loaded()
        let draft = try await scheduledDraft(f)
        let session = try await openDocked(f, draft)
        await soon { registry.isOpen(draft.id) }

        f.compose.scheduledSendHeldOpen(draft.id)
        #expect(f.toasts.contains { $0.hasSuffix("It's waiting because its draft is open.") })
        f.compose.close(session)
        #expect(!f.toasts.contains { $0.hasSuffix("It's waiting because its draft is open.") })
        #expect(!f.recorder.calls.contains("send"))
    }

    private static let waiting = "It's waiting because its draft is open."

    private func heldOpenNotices(_ f: ComposeFixture) -> [Toast] {
        f.env.notices.toasts.filter { $0.message.hasPrefix("Scheduled message to ") }
    }

    @Test func theHeldOpenNoticeStaysThroughOtherToastsAndComesBackOnTheNextPassOnceDismissed() async throws {
        let (f, registry) = fixture()
        await f.loaded()
        let draft = try await scheduledDraft(f)
        _ = try await openDocked(f, draft)
        await soon { registry.isOpen(draft.id) }

        f.compose.scheduledSendHeldOpen(draft.id, dueAt: fixedNow)
        let notice = try #require(heldOpenNotices(f).first)
        #expect(notice.message.hasSuffix(Self.waiting) && notice.pinned)
        #expect(notice.message.contains("was due today "), "it says when the message was due")
        for _ in 0..<3 { f.env.notices.post("Archived", style: .undo, holdsWindow: true) }
        #expect(heldOpenNotices(f).map(\.id) == [notice.id], "undo toasts never push it out")

        f.env.notices.dismiss(notice.id)
        #expect(heldOpenNotices(f).isEmpty)
        f.compose.scheduledSendHeldOpen(draft.id, dueAt: fixedNow)
        f.compose.scheduledSendHeldOpen(draft.id, dueAt: fixedNow)
        #expect(heldOpenNotices(f).count == 1, "the next held pass shows it again, once")
        #expect(!f.recorder.calls.contains("send"))
    }

    @Test func undoingTheDiscardOfAHeldDraftShowsTheHeldOpenNotice() async throws {
        let (f, registry) = fixture()
        await f.loaded()
        let draft = try await scheduledDraft(f)
        let session = try await openDocked(f, draft)
        await soon { registry.isOpen(draft.id) }

        #expect(await f.run(.discardDraft, in: session))
        await f.toast("Discarded draft")
        // A held pass inside the discard window has no composer to show it in
        f.compose.scheduledSendHeldOpen(draft.id, dueAt: fixedNow)
        #expect(heldOpenNotices(f).isEmpty)

        #expect(await f.run(.undo))
        await soon { f.compose.windowSession === session }
        f.compose.scheduledSendHeldOpen(draft.id, dueAt: fixedNow)
        #expect(heldOpenNotices(f).count == 1 && heldOpenNotices(f).first?.message.hasSuffix(Self.waiting) == true)
        #expect(!f.recorder.calls.contains("send"))
    }

    @Test func afterTheSchedulerGivesUpTheNoticeSaysTheMessageWasNotSent() async throws {
        let (f, registry) = fixture()
        await f.loaded()
        let draft = try await scheduledDraft(f)
        let session = try await openDocked(f, draft)
        await soon { registry.isOpen(draft.id) }

        f.compose.scheduledSendHeldOpen(draft.id, dueAt: fixedNow)
        #expect(f.compose.scheduledSendHeldOpenExpired(draft.id))
        let notice = try #require(heldOpenNotices(f).first)
        #expect(heldOpenNotices(f).count == 1, "the waiting notice is replaced, not joined")
        #expect(notice.message.hasSuffix("wasn't sent: its time passed while the draft was open."))
        #expect(notice.actionTitle == "Send now" && notice.secondaryActionTitle == "Show draft")
        #expect(notice.expiresAt == nil && notice.pinned)

        // A held pass already under way doesn't bring the waiting text back
        f.compose.scheduledSendHeldOpen(draft.id, dueAt: fixedNow)
        #expect(heldOpenNotices(f).map(\.id) == [notice.id])

        f.compose.close(session)
        #expect(heldOpenNotices(f).isEmpty)
        #expect(!f.compose.scheduledSendHeldOpenExpired(draft.id), "with no composer the app tells it another way")
        #expect(!f.recorder.calls.contains("send"))
    }

    @Test func withNoUndoWindowADiscardTooLateToStopTheSendSaysSo() async throws {
        let f = ComposeFixture()
        await f.loaded()
        try await f.store.set(AppSettings.undoSendSeconds, 0)
        #expect(await f.run(.reply))
        let session = try #require(f.compose.windowSession)
        await session.settle()
        session.updateBody(doc("Already going"))
        let checkpoint = Checkpoint()
        f.recorder.holdSends(at: checkpoint)
        let store = f.store
        // The drainer takes the send before the discard's cancel reaches the store
        f.recorder.beforeCancellingSends { token in _ = try? await store.sendNow(token) }

        guard case .started(let sending) = f.compose.send(session) else {
            Issue.record("expected the send to start")
            return
        }
        await checkpoint.arrived()
        #expect(await f.run(.discardDraft, in: session))
        await f.toast("Discarded draft")
        checkpoint.release()
        await sending.value
        #expect(f.recorder.calls.contains("cancelSend"))
        #expect(!f.toasts.contains("Discarded draft"), "no Discarded draft for a message that went out")
        #expect(f.postedToasts.contains(ComposeManager.tooLateToDiscardText))

        f.discardGate.release()
        await f.compose.settle()
        #expect(!f.recorder.calls.contains("discardDraft"))
        #expect(!f.postedToasts.contains { $0.hasPrefix("Couldn't discard") })
        #expect(f.store.sentMessages.count == 1)
    }

    @Test func cancellingASendLaterTheSchedulerJustTookSaysItIsTooLate() async throws {
        let (f, _) = fixture()
        await f.loaded()
        let draft = try await scheduledDraft(f)
        let thread = try #require(draft.thread)
        let store = f.store
        let key = draft.id
        f.recorder.beforeCancellingSchedules { _ = try? await store.send(key, undoWindow: .zero) }

        guard case .started(let cancelling) = f.compose.cancelScheduledSend(in: thread) else {
            Issue.record("expected the cancel to start")
            return
        }
        await cancelling.value
        #expect(f.postedToasts.contains(ComposeManager.tooLateToCancelText))
        #expect(!f.postedToasts.contains { $0.hasPrefix("Send later canceled") })
    }

    @Test func deleteInDraftsSaysSoWhenTheSchedulerTookTheDraftFirst() async throws {
        let (f, registry) = fixture()
        await f.loaded()
        let draft = try await scheduledDraft(f)
        let thread = try #require(draft.thread)

        f.compose.deleteDrafts(in: [thread], applyLocally: { {} })
        await soon { registry.isOpen(draft.id) }
        await f.toast("Deleted draft")
        // The scheduler's pass read the draft before the hold and sends it anyway
        _ = try await f.store.send(draft.id, undoWindow: .zero)
        f.discardGate.release()
        await soon { f.recorder.calls.contains("discardDrafts") }
        await f.compose.settle()
        #expect(f.postedToasts.contains("One draft wasn't deleted: it was already on its way."))
        #expect(await f.draftRow(draft.id)?.status == .sending)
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
