import Foundation
import MailActions
import MailFakes
import MailModel
import OpenHumanCore
import Testing
@testable import MailFeatures

/// Sending a scheduled draft from its composer replaces the schedule: Undo leaves a plain draft that nothing sends, and
/// the reminder chosen with the schedule goes with the send. Cancel, Send now and batch send never contradict a send
/// already going out or a Discard still in its undo window.
@MainActor
@Suite(.serialized) struct ScheduledSendNowUndoTests {
    private func fixture(platform: SystemPlatform? = nil) -> (ComposeFixture, OpenDraftRegistry) {
        let f = ComposeFixture(platform: platform)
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

    private func openDocked(_ f: ComposeFixture, _ draft: DraftSummary) async throws -> ComposeSession {
        let thread = try #require(draft.thread)
        f.router.open(thread)
        await soon { f.router.reader?.thread == thread && f.router.reader?.state == .loaded }
        let session = try #require(await f.compose.openDraft(draft.id).value)
        #expect(session.placement == .docked(thread))
        return session
    }

    private func pendingReminders(_ f: ComposeFixture) async -> [PendingSendReminder] {
        (try? await f.store.get(ComposeSettings.pendingSendReminders)) ?? []
    }

    private func reminder(_ f: ComposeFixture, _ thread: ThreadKey) async -> ReminderItem? {
        do {
            for try await items in f.store.reminders(ComposeFixture.work) { return items.first { $0.thread == thread } }
        } catch {}
        return nil
    }

    private func sendCalls(_ f: ComposeFixture) -> Int { f.recorder.calls.filter { $0 == "send" }.count }

    @Test func undoingASendFromTheHeldOpenNoticeLeavesAPlainDraftThatNothingSends() async throws {
        let (f, registry) = fixture()
        await f.loaded()
        let draft = try await scheduledDraft(f)
        let thread = try #require(draft.thread)
        let reminderDue = fixedNow.addingTimeInterval(5 * 86_400)
        let chosen = PendingSendReminder(draft: draft.id, thread: thread, dueAt: reminderDue, kind: .ifNoReply,
                                         sendAt: draft.sendAt)
        try await f.store.set(ComposeSettings.pendingSendReminders, [chosen])
        let session = try await openDocked(f, draft)
        await soon { registry.isOpen(draft.id) }

        // The scheduler holds the past-due draft for its open composer; the notice's Send now sends it from there
        f.compose.scheduledSendHeldOpen(draft.id, dueAt: fixedNow)
        let notice = try #require(f.env.notices.toasts.first { $0.message.hasPrefix("Scheduled message to ") })
        await f.env.notices.activate(notice.id)
        // The send's own Undo is on the stack only once its toast shows. Before that, Send and mark done may still be
        // archiving the conversation, and ⌘Z would undo that instead of the send
        await f.toast("Reply sent.")
        #expect(f.compose.heldSendCount == 1)
        #expect(await f.draftRow(draft.id)?.status == .sending)

        #expect(await f.run(.undo))
        await soon { f.compose.windowSession === session && session.isOpen }
        let back = await f.draftRow(draft.id)
        #expect(back?.status == .editing)
        #expect(back?.sendAt == nil, "a plain draft, not back on its past-due schedule")
        #expect(session.notice == ComposeManager.unscheduledByUndoNotice)
        #expect(session.pendingReminder == ComposeSession.PendingReminder(dueAt: reminderDue, kind: .ifNoReply),
                "the reminder chosen with the schedule stays chosen on the draft")

        f.compose.close(session)
        // The undone send's watcher still sleeps out its window on the held gate; settling waits for it
        f.heldGate.release()
        await f.settled()
        #expect(!registry.isOpen(draft.id))
        // The corpus's other scheduled draft (no conversation, due in a day) is due too and goes out; this one never
        let report = f.store.runSchedulers(now: fixedNow.addingTimeInterval(7 * 86_400))
        #expect(!report.sent.contains(draft.id), "closing the window never sends the message whose send was undone")
        f.store.completeHeldSends()
        await f.settled()
        #expect(!f.store.sentMessages.contains { $0.draft == draft.id })
        #expect(sendCalls(f) == 1)
        let after = await f.draftRow(draft.id)
        #expect(after?.status == .editing && after?.sendAt == nil)
        let waiting = await pendingReminders(f)
        #expect(!waiting.contains { $0.draft == draft.id }, "no reminder waits for an undone send")
        #expect(await reminder(f, thread)?.dueAt != reminderDue)
    }

    @Test func undoingCommandReturnOnADraftScheduledForLaterAlsoDropsTheSchedule() async throws {
        let (f, registry) = fixture()
        await f.loaded()
        let draft = try await scheduledDraft(f)
        let session = try await openDocked(f, draft)
        await soon { registry.isOpen(draft.id) }

        #expect(await f.run(.send, in: session))
        // As above: ⌘Z waits for the send's own Undo, not the mark done that comes with it
        await f.toast("Reply sent.")
        #expect(f.compose.heldSendCount == 1)
        #expect(await f.run(.undo))
        await soon { f.compose.windowSession === session && session.isOpen }
        let back = await f.draftRow(draft.id)
        #expect(back?.status == .editing && back?.sendAt == nil)
        #expect(session.notice == ComposeManager.unscheduledByUndoNotice)

        f.compose.close(session)
        // The undone send's watcher still sleeps out its window on the held gate; settling waits for it
        f.heldGate.release()
        await f.settled()
        // The corpus's other scheduled draft is due by then too and goes out; this one never
        let past = try #require(draft.sendAt).addingTimeInterval(86_400)
        let report = f.store.runSchedulers(now: past)
        #expect(!report.sent.contains(draft.id), "its old time no longer sends it")
        f.store.completeHeldSends()
        await f.settled()
        #expect(!f.store.sentMessages.contains { $0.draft == draft.id })
        #expect(sendCalls(f) == 1)
        let after = await f.draftRow(draft.id)
        #expect(after?.status == .editing && after?.sendAt == nil)
    }

    @Test func aReminderChosenWithTheScheduleGoesWithASendFromTheComposer() async throws {
        let (f, _) = fixture()
        await f.loaded()
        let thread = try #require(f.router.list?.cursor)
        #expect(await f.run(.reply))
        let session = try #require(f.compose.windowSession)
        await session.settle()
        session.updateBody(doc("Later, with a nudge"))
        #expect(f.compose.remind(from: session))
        #expect(try #require(f.timePicker).chooseNumber(1))
        let at = fixedNow.addingTimeInterval(7_200)
        await f.compose.schedule(session, at: at)
        let draft = try #require(session.draftKey)
        await eventuallyAsync { await pendingReminders(f).contains { $0.draft == draft && $0.sendAt == at } }
        let intent = try #require(await pendingReminders(f).first { $0.draft == draft })

        let reopened = try #require(await f.compose.openDraft(draft).value)
        await reopened.settle()
        #expect(await f.run(.send, in: reopened))
        await soon { f.compose.heldSendCount == 1 }
        #expect(await f.draftRow(draft)?.sendAt == nil)
        f.heldGate.release()
        f.store.completeHeldSends()
        await f.settled()
        #expect(f.store.sentMessages.map(\.draft) == [draft])

        await eventuallyAsync { await reminder(f, thread)?.dueAt == intent.dueAt }
        #expect(await reminder(f, thread)?.kind == intent.kind)
        await eventuallyAsync { await pendingReminders(f).isEmpty }
    }

    @Test func cancellingSendLaterInTheComposerWhileTheDraftGoesOutSaysItIsTooLate() async throws {
        let (f, registry) = fixture()
        await f.loaded()
        let draft = try await scheduledDraft(f)
        let session = try await openDocked(f, draft)
        await soon { registry.isOpen(draft.id) && session.sendAt != nil }
        let store = f.store
        let key = draft.id
        // Another device's scheduler sends it just before the cancel reaches the store
        f.recorder.beforeCancellingSchedules { _ = try? await store.send(key, undoWindow: .zero) }

        guard case .started(let cancelling) = f.compose.cancelSendLater(session) else {
            Issue.record("expected the cancel to start")
            return
        }
        await cancelling.value
        #expect(f.recorder.calls.contains("cancelScheduledSend"))
        #expect(f.postedToasts.contains(ComposeManager.tooLateToCancelText))
        #expect(!f.postedToasts.contains { $0.hasPrefix("Send later canceled") })
        let undoTitles = f.env.undo?.stack.map { String(localized: $0.title) } ?? []
        #expect(!undoTitles.contains { $0.hasPrefix("Send later canceled") }, "no Undo that would schedule it again")
    }

    @Test func sendNowFindsNothingScheduledWhileADiscardIsInItsWindow() async throws {
        let answers = SendNowAnswers(true)
        let (f, _) = fixture(platform: answers.platform)
        await f.loaded()
        let draft = try await scheduledDraft(f)
        let thread = try #require(draft.thread)
        let session = try await openDocked(f, draft)
        await soon { session.sendAt != nil }
        #expect(await f.run(.discardDraft, in: session))
        await f.toast("Discarded draft")
        await soon { f.recorder.calls.contains("cancelScheduledSend") }

        #expect(await f.compose.sendScheduledNow(in: thread) == nil)
        #expect(answers.asked.isEmpty, "refused before asking")
        #expect(f.postedToasts.contains { $0.hasPrefix("Nothing is scheduled") })
        #expect(!f.recorder.calls.contains("send"))

        f.discardGate.release()
        await soon { f.recorder.calls.contains("discardDraft") }
        await f.settled()
        #expect(await f.draftRow(draft.id) == nil)
        #expect(!f.postedToasts.contains { $0.hasPrefix("Couldn't discard") })
        #expect(f.store.sentMessages.isEmpty)
    }

    // The schedule comes off in the store when the discard's window opens. A crash inside the window loses the
    // in-memory hold, and the fake's scheduler, which ignores that hold, stands in for the next launch
    @Test func aCrashInsideADiscardsWindowLeavesAPlainDraftThatNothingSends() async throws {
        let (f, registry) = fixture()
        await f.loaded()
        let draft = try await scheduledDraft(f)
        let sendAt = try #require(draft.sendAt)
        let session = try await openDocked(f, draft)
        await soon { registry.isOpen(draft.id) && session.sendAt != nil }
        #expect(await f.run(.discardDraft, in: session))
        await f.toast("Discarded draft")
        await soon { f.recorder.calls.contains("cancelScheduledSend") }

        let parked = try #require(await f.draftRow(draft.id))
        #expect(parked.status == .editing && parked.sendAt == nil)
        #expect(parked.fields.subject == draft.fields.subject, "the text is kept")
        let report = f.store.runSchedulers(now: sendAt.addingTimeInterval(3_600))
        #expect(!report.sent.contains(draft.id))
        #expect(!f.store.sentMessages.contains { $0.draft == draft.id })
        #expect(sendCalls(f) == 0)

        f.discardGate.release()
        await f.settled()
        #expect(await f.draftRow(draft.id) == nil)
    }

    @Test func undoingADiscardPutsAScheduleThatIsStillAheadBack() async throws {
        let (f, registry) = fixture()
        await f.loaded()
        let draft = try await scheduledDraft(f)
        let thread = try #require(draft.thread)
        let sendAt = try #require(draft.sendAt)
        let chosen = PendingSendReminder(draft: draft.id, thread: thread, dueAt: sendAt.addingTimeInterval(3 * 86_400),
                                         kind: .ifNoReply, sendAt: sendAt)
        try await f.store.set(ComposeSettings.pendingSendReminders, [chosen])
        let session = try await openDocked(f, draft)
        await soon { registry.isOpen(draft.id) && session.sendAt != nil }
        #expect(await f.run(.discardDraft, in: session))
        await f.toast("Discarded draft")
        await soon { f.recorder.calls.contains("cancelScheduledSend") }
        #expect(await f.draftRow(draft.id)?.status == .editing)

        #expect(await f.run(.undo))
        await soon { session.isOpen }
        await eventuallyAsync { await f.draftRow(draft.id)?.status == .scheduled }
        let back = try #require(await f.draftRow(draft.id))
        #expect(back.sendAt == sendAt)
        #expect(session.notice == nil)
        await eventuallyAsync { await pendingReminders(f).contains { $0.draft == draft.id && $0.sendAt == sendAt } }

        f.discardGate.release()
        await f.settled()
        #expect(await f.draftRow(draft.id)?.status == .scheduled, "the discard's window ended without discarding it")
        #expect(f.store.sentMessages.isEmpty)
    }

    @Test func undoingADeleteInDraftsPutsAScheduleThatIsStillAheadBack() async throws {
        let (f, _) = fixture()
        await f.loaded()
        let draft = try await scheduledDraft(f)
        let thread = try #require(draft.thread)
        let sendAt = try #require(draft.sendAt)
        f.compose.deleteDrafts(in: [thread], applyLocally: { {} })
        await f.toast("Deleted draft")
        await soon { f.recorder.calls.contains("cancelScheduledSend") }
        let parked = await f.draftRow(draft.id)
        #expect(parked?.status == .editing && parked?.sendAt == nil)
        #expect(!f.store.runSchedulers(now: sendAt.addingTimeInterval(60)).sent.contains(draft.id))

        #expect(await f.run(.undo))
        await eventuallyAsync { await f.draftRow(draft.id)?.status == .scheduled }
        #expect(await f.draftRow(draft.id)?.sendAt == sendAt)
        f.discardGate.release()
        await f.settled()
        #expect(await f.draftRow(draft.id)?.status == .scheduled)
    }

    @Test func aReminderChosenWithTheScheduleGoesWithSendScheduledNow() async throws {
        let answers = SendNowAnswers(true)
        let (f, _) = fixture(platform: answers.platform)
        await f.loaded()
        let draft = try await scheduledDraft(f)
        let thread = try #require(draft.thread)
        let reminderDue = fixedNow.addingTimeInterval(5 * 86_400)
        let chosen = PendingSendReminder(draft: draft.id, thread: thread, dueAt: reminderDue, kind: .ifNoReply,
                                         sendAt: draft.sendAt)
        try await f.store.set(ComposeSettings.pendingSendReminders, [chosen])

        let start = await f.compose.sendScheduledNow(in: thread)
        #expect(start?.batch != nil)
        let waiting = await pendingReminders(f)
        #expect(waiting.contains { $0.draft == draft.id && $0.sendAt == nil && $0.dueAt == reminderDue },
                "the reminder now waits for this send")
        f.heldGate.release()
        f.store.completeHeldSends()
        await f.settled()
        #expect(f.store.sentMessages.map(\.draft) == [draft.id])
        await eventuallyAsync { await reminder(f, thread)?.dueAt == reminderDue }
        await eventuallyAsync { await pendingReminders(f).isEmpty }
    }

    @Test func batchSendSkipsADraftWhoseDeleteIsInItsWindow() async throws {
        let (f, _) = fixture()
        await f.loaded()
        let draft = try await replyDraft(f)
        let thread = try #require(draft.thread)
        f.compose.deleteDrafts(in: [thread], applyLocally: { {} })
        await f.toast("Deleted draft")

        let model = try #require(await f.compose.presentBatchSend(threads: [thread]))
        #expect(model.plan.ready.isEmpty)
        #expect(model.plan.skipped.map(\.reason) == [.beingDiscarded])
        #expect(model.text(for: .beingDiscarded) == "Being discarded: undo that to send it")
        #expect(!f.recorder.calls.contains("send"))
    }

    @Test func undoWindowsEndOnTheUndoClock() async throws {
        let f = ComposeFixture()
        await f.loaded()
        #expect(await f.run(.reply))
        let session = try #require(f.compose.windowSession)
        await session.settle()
        session.updateBody(doc("On the test clock"))
        #expect(await f.run(.send, in: session))
        await f.toast("Reply sent.")
        let send = try #require(f.env.undo?.stack.last)
        #expect(send.expiresAt == fixedNow.addingTimeInterval(10), "the send's window, on the fixture's clock")

        let other = try #require(f.compose.openNew(placement: .modal))
        other.to.text = "dana@acme.example,"
        other.updateBody(doc("Not this one"))
        await other.settle()
        #expect(await f.run(.discardDraft, in: other))
        await f.toast("Discarded draft")
        let discard = try #require(f.env.undo?.stack.last)
        #expect(discard.expiresAt == fixedNow.addingTimeInterval(6))
        #expect(f.env.undo?.canUndo == true)
    }
}
