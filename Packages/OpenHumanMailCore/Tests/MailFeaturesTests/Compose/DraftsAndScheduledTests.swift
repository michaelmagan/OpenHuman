import Foundation
import MailActions
import MailFakes
import MailModel
import OpenHumanCore
import Testing
@testable import MailFeatures

@MainActor
@Suite(.serialized) struct DraftsAndScheduledTests {
    private func drafts(_ f: ComposeFixture) async -> [DraftSummary] {
        do { for try await rows in f.store.drafts(ComposeFixture.work, review: false) { return rows } } catch {}
        return []
    }

    private func show(_ f: ComposeFixture, _ location: MailLocation) async {
        f.router.go(to: location)
        await soon { f.router.location == location && f.router.list?.state == .loaded && f.router.list?.cursor != nil }
    }

    private func scheduledRow(_ f: ComposeFixture) async throws -> (ThreadKey, DraftSummary) {
        await show(f, .system(.scheduled))
        let thread = try #require(f.router.list?.cursor)
        let draft = try #require(await drafts(f).first { $0.thread == thread && $0.status == .scheduled })
        return (thread, draft)
    }

    @Test func enterOnADraftsRowResumesItsDraftUnderItsConversationAndEditsSaveIntoIt() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let own = try #require(await drafts(f).first { $0.source == .user && $0.status == .editing && $0.mode == .reply })
        let thread = try #require(own.thread)
        await show(f, .system(.drafts))
        f.router.list?.setCursor(thread)
        #expect(f.router.list?.cursor == thread)
        #expect(await f.run(.openThread))
        await soon { f.compose.windowSession?.draftKey == own.id }
        let session = try #require(f.compose.windowSession)
        #expect(session.placement == .docked(thread), "a reply docks under its conversation, as r does")
        #expect(f.router.mode == .reader && f.router.reader?.thread == thread)
        #expect(f.router.location == .system(.drafts), "Esc goes back to Drafts")
        #expect(session.mode == .reply && session.to.tokens.map(\.email) == own.fields.to.map(\.email))
        #expect(!f.recorder.calls.contains("createDraft"), "the stored draft, not a second one")

        session.updateBody(doc("Edited after resuming"))
        await soon { f.recorder.calls.contains("updateDraft") && session.saveState == .saved }
        #expect(try #require(await f.draftRow(own.id)).fields.bodyHTML.contains("Edited after resuming"))

        f.compose.close(session)
        await f.compose.settle()
        #expect(await f.draftRow(own.id) != nil && f.recorder.calls.contains("flushDraft"))
        #expect(!f.recorder.calls.contains("discardDraft") && !f.recorder.calls.contains("send"))
    }

    @Test func deleteInDraftsDiscardsTheDraftsAfterTheWindowAndTrashesNothing() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let own = try #require(await drafts(f).first { $0.source == .user && $0.status == .editing && $0.mode == .reply })
        let thread = try #require(own.thread)
        await show(f, .system(.drafts))
        f.router.list?.setCursor(thread)
        #expect(await f.run(.trash))
        await soon { f.router.list?.rows.contains { $0.id == thread } == false }
        await f.toast("Deleted draft")
        #expect(!f.recorder.calls.contains("discardDrafts"), "nothing reaches Gmail inside the window")
        #expect(await f.run(.undo))
        await soon { f.router.list?.rows.contains { $0.id == thread } == true }
        #expect(await f.draftRow(own.id) != nil)

        f.router.list?.setCursor(thread)
        #expect(await f.run(.trash))
        f.discardGate.release()
        await soon { f.recorder.calls.contains("discardDrafts") }
        await f.compose.settle()
        #expect(await f.draftRow(own.id) == nil)
        let trashed = f.recorder.commands.contains { if case .trash = $0 { true } else { false } }
        #expect(!trashed, "the conversation's own messages are not trashed")
    }

    @Test func aDraftIsFoundByItsGmailConversationWhenItsRowChanged() {
        let account = ComposeFixture.work
        let listed = ThreadKey(account: account, rowID: 7, gmailThreadID: GmailThreadID("thread-a"))
        let earlier = ThreadKey(account: account, rowID: 3, gmailThreadID: GmailThreadID("thread-a"))
        let other = ThreadKey(account: account, rowID: 8, gmailThreadID: GmailThreadID("thread-b"))
        func draft(_ id: String, _ thread: ThreadKey?) -> DraftSummary {
            DraftSummary(id: DraftKey(id), account: account, thread: thread, mode: .new, fields: DraftFields(subject: id),
                         updatedAt: fixedNow)
        }
        let rows = [draft("unlinked", nil), draft("earlier", earlier), draft("other", other)]
        #expect(ComposeManager.drafts(rows, in: listed).map(\.id.rawValue) == ["earlier"])
        let exact = rows + [draft("exact", listed)]
        #expect(ComposeManager.drafts(exact, in: listed).map(\.id.rawValue) == ["exact"])
        #expect(ComposeManager.drafts(rows, in: ThreadKey(account: AccountID(2), rowID: 7,
                                                          gmailThreadID: GmailThreadID("thread-a"))).isEmpty)
    }

    @Test func aStoredReplyDraftReopenedAndClosedWithoutTypingIsKept() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let own = try #require(await drafts(f).first { $0.source == .user && $0.status == .editing && $0.mode == .reply })
        let session = try #require(await f.compose.openDraft(own.id).value)
        await session.settle()
        #expect(!session.hasUserEdits)
        f.compose.close(session)
        await f.compose.settle()
        #expect(!f.recorder.calls.contains("discardDraft"), "only a skeleton this composer created is dropped on close")
        #expect(await f.draftRow(own.id) != nil)

        let scheduled = try #require(await drafts(f).first { $0.status == .scheduled && $0.thread != nil })
        let again = try #require(await f.compose.openDraft(scheduled.id).value)
        await again.settle()
        f.compose.close(again)
        await f.compose.settle()
        #expect(await f.draftRow(scheduled.id)?.status == .scheduled)
        #expect(!f.recorder.calls.contains("discardDraft"))
    }

    @Test func enterOnAScheduledRowOpensItsScheduledDraftWithSendsAt() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let (_, scheduled) = try await scheduledRow(f)
        #expect(await f.run(.openThread))
        await soon { f.compose.windowSession?.draftKey == scheduled.id }
        let session = try #require(f.compose.windowSession)
        #expect(session.sendAt == scheduled.sendAt && session.draftStatus == .scheduled)
        #expect(f.env.actions.availability(.cancelSendLater, host: session) == .enabled, "the chip's Cancel")
        #expect(f.env.actions.availability(.sendLater, host: session) == .enabled, "the chip's Reschedule")
        #expect(!f.recorder.calls.contains("scheduleSend") && !f.recorder.calls.contains("cancelScheduledSend"))
    }

    @Test func openDraftShowsWhereTheRowHasADraftAndBringsItUpInTheConversation() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let own = try #require(await drafts(f).first { $0.source == .user && $0.status == .editing && $0.mode == .reply })
        let thread = try #require(own.thread)
        f.router.go(to: .system(.allMail))
        await soon { f.router.list?.state == .loaded && f.router.list?.index(of: thread) != nil }
        let plain = try #require(f.router.list?.rows.first { $0.draftCount == 0 && $0.scheduledSendAt == nil })
        f.router.list?.setCursor(plain.id)
        #expect(f.env.actions.availability(.openDraft, host: f.router) == .hidden)
        #expect(f.env.actions.availability(.cancelScheduledSend, host: f.router) == .hidden)
        #expect(f.env.actions.availability(.rescheduleSend, host: f.router) == .hidden)
        f.router.list?.setCursor(thread)
        #expect(f.env.actions.availability(.openDraft, host: f.router) == .enabled)

        #expect(await f.run(.openThread))
        #expect(f.router.reader?.thread == thread && f.compose.windowSession == nil)
        let context = ReaderActions.context(host: f.router, thread: thread, lastMessage: nil)
        let offered = ReaderActions.offeredThreadActions(registry: f.env.actions, host: f.router, context: context).map(\.id)
        #expect(offered.contains(.openDraft) && offered.contains(.remind))
        #expect(ReaderActions.symbol(for: .openDraft) == "pencil")
        #expect(await f.run(.openDraft))
        await soon { f.compose.windowSession?.draftKey == own.id }
        #expect(f.compose.windowSession?.placement == .docked(thread))
    }

    @Test func cancelFromAScheduledRowGoesBackToADraftWithUndo() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let (thread, scheduled) = try await scheduledRow(f)
        let at = try #require(scheduled.sendAt)
        #expect(f.env.actions.availability(.cancelScheduledSend, host: f.router) == .enabled)
        #expect(f.env.actions.availability(.rescheduleSend, host: f.router) == .enabled)
        #expect(await f.run(.cancelScheduledSend))
        await f.toast("Send later canceled")
        #expect(f.recorder.calls.contains("cancelScheduledSend") && !f.recorder.calls.contains("send"))
        let canceled = try #require(await f.draftRow(scheduled.id))
        #expect(canceled.status == .editing && canceled.sendAt == nil)
        await soon { f.router.list?.index(of: thread) == nil }

        #expect(await f.run(.undo))
        #expect(f.recorder.calls.contains("scheduleSend"))
        #expect(await f.draftRow(scheduled.id)?.sendAt == at)
        await soon { f.router.list?.index(of: thread) != nil }
    }

    @Test func rescheduleFromARowTakesAFutureTimeOnlyAndUndoesToTheEarlierOne() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let (thread, scheduled) = try await scheduledRow(f)
        let before = try #require(scheduled.sendAt)
        #expect(await f.run(.rescheduleSend))
        let picker = try #require(f.timePicker)
        #expect(picker.kind == .sendLater && picker.targets == [thread])
        #expect(picker.chooseNumber(1))
        await f.compose.settle()
        let moved = ScheduleStamp.floorToMinute(fixedNow.addingTimeInterval(3_600))
        #expect(await f.draftRow(scheduled.id)?.sendAt == moved)
        await f.toast("Rescheduled for ")
        #expect(!f.recorder.calls.contains("send") && !f.recorder.calls.contains("sendNow"), "moving a send never sends")

        let schedules = f.recorder.calls.filter { $0 == "scheduleSend" }.count
        await f.compose.reschedule(scheduled.id, at: fixedNow.addingTimeInterval(30), previous: moved, thread: thread)
        await f.toast("Pick a time at least a minute from now")
        #expect(f.recorder.calls.filter { $0 == "scheduleSend" }.count == schedules)
        #expect(await f.draftRow(scheduled.id)?.sendAt == moved)

        #expect(await f.run(.undo))
        #expect(await f.draftRow(scheduled.id)?.sendAt == before)
    }

    @Test func rescheduleFromARowKeepsOnlyIfNoReplyAndUndoRestoresIt() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let (thread, original) = try await scheduledRow(f)
        let before = try #require(original.sendAt)
        try await f.store.scheduleSend(original.id, at: before, condition: .ifNoReply)
        let scheduled = try #require(await f.draftRow(original.id))
        #expect(scheduled.sendCondition == .ifNoReply)
        #expect(await f.run(.rescheduleSend))
        let picker = try #require(f.timePicker)
        #expect(picker.targets == [thread] && picker.onlyIfNoReply, "the card starts from the current condition")
        #expect(picker.chooseNumber(1))
        await f.compose.settle()
        let moved = ScheduleStamp.floorToMinute(fixedNow.addingTimeInterval(3_600))
        #expect(await f.draftRow(scheduled.id)?.sendAt == moved)
        #expect(f.store.sendCondition(scheduled.id) == .ifNoReply)
        #expect(f.recorder.calls.contains("scheduleSend:ifNoReply"))
        await f.toast("Rescheduled for ")
        #expect(f.toasts.contains { $0.hasPrefix("Rescheduled for ") && $0.contains(" if no reply") })

        #expect(await f.run(.undo))
        #expect(await f.draftRow(scheduled.id)?.sendAt == before)
        #expect(f.store.sendCondition(scheduled.id) == .ifNoReply, "undo puts back the earlier time and condition")

        await f.compose.reschedule(scheduled.id, at: fixedNow.addingTimeInterval(7_200), condition: .always,
                                   previous: before, previousCondition: .ifNoReply, thread: thread)
        #expect(f.store.sendCondition(scheduled.id) == .always, "turning the box off is an explicit choice")
    }

    @Test func undoingACanceledIfNoReplySendRestoresTheCondition() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let (_, original) = try await scheduledRow(f)
        let at = try #require(original.sendAt)
        try await f.store.scheduleSend(original.id, at: at, condition: .ifNoReply)
        #expect(await f.draftRow(original.id)?.sendCondition == .ifNoReply)
        #expect(await f.run(.cancelScheduledSend))
        await f.toast("Send later canceled")
        #expect(f.store.sendCondition(original.id) == nil)
        #expect(await f.run(.undo))
        #expect(await f.draftRow(original.id)?.sendAt == at)
        #expect(f.store.sendCondition(original.id) == .ifNoReply)
    }

    @Test func theComposerRefusesASendLaterTimeLessThanAMinuteAhead() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let session = try #require(f.compose.openNew(placement: .modal))
        session.to.text = "dana@acme.example,"
        session.updateBody(doc("Soon"))
        await f.compose.schedule(session, at: fixedNow.addingTimeInterval(20))
        #expect(session.notice?.text == "Pick a time at least a minute from now.")
        #expect(!f.recorder.calls.contains("scheduleSend") && f.compose.windowSession === session)
    }

    @Test func withConfirmEverySendOnTheMoveOpensTheDraftWhereTheCardAsks() async throws {
        let f = ComposeFixture(isLiveAccount: true)
        await f.loaded()
        try await f.store.set(SendSettings.confirmEverySend, true)
        let (_, scheduled) = try await scheduledRow(f)
        #expect(await f.run(.rescheduleSend))
        await soon { f.compose.windowSession?.draftKey == scheduled.id }
        #expect(f.timePicker == nil && !f.recorder.calls.contains("scheduleSend"))
        await f.toast("Confirm before sending is on")
    }

    @Test func withTheSendLaterModuleOffTheRowActionsAreGone() async throws {
        let f = ComposeFixture(flags: FeatureFlags().with(.sendLater, false))
        await f.loaded()
        #expect(!f.env.actions.contains(.cancelScheduledSend) && !f.env.actions.contains(.rescheduleSend))
        #expect(f.env.actions.contains(.openDraft), "opening a draft is the composer's own (core)")
    }

    private func reminder(_ f: ComposeFixture, _ thread: ThreadKey) async -> ReminderItem? {
        do {
            for try await items in f.store.reminders(ComposeFixture.work) { return items.first { $0.thread == thread } }
        } catch {}
        return nil
    }

    private func pendingReminders(_ f: ComposeFixture) async -> [PendingSendReminder] {
        (try? await f.store.get(ComposeSettings.pendingSendReminders)) ?? []
    }

    private func scheduleReplyWithReminder(_ f: ComposeFixture, at: Date) async throws -> (ThreadKey, DraftKey, ReminderItem?) {
        await f.loaded()
        let thread = try #require(f.router.list?.cursor)
        let before = await reminder(f, thread)
        #expect(await f.run(.reply))
        let session = try #require(f.compose.windowSession)
        await session.settle()
        session.updateBody(doc("Later, with a nudge"))
        #expect(f.compose.remind(from: session))
        #expect(try #require(f.timePicker).chooseNumber(1))
        #expect(session.pendingReminder?.kind == .ifNoReply)
        await f.compose.schedule(session, at: at)
        #expect(f.recorder.calls.contains("scheduleSend"))
        let draft = try #require(session.draftKey)
        await eventuallyAsync { await pendingReminders(f).contains { $0.draft == draft && $0.sendAt == at } }
        return (thread, draft, before)
    }

    @Test func aReplysReminderStartsOnlyWhenItsScheduledSendGoesOut() async throws {
        let f = ComposeFixture()
        let at = fixedNow.addingTimeInterval(7_200)
        let (thread, draft, before) = try await scheduleReplyWithReminder(f, at: at)
        #expect(await reminder(f, thread) == before, "nothing is set while the message waits to go out")
        #expect(!f.postedToasts.contains { $0.hasPrefix("Reminder set for") })

        f.store.deliverMessage(account: ComposeFixture.work, to: thread,
                               from: EmailAddress(name: "Some One", email: "someone@else.example"), unread: false,
                               at: fixedNow.addingTimeInterval(1_800))
        #expect(f.store.runSchedulers(now: at).sent.contains(draft))
        await eventuallyAsync { let now = await reminder(f, thread); return now?.kind == .ifNoReply && now != before }
        await eventuallyAsync { await pendingReminders(f).isEmpty }
        let set = try #require(await reminder(f, thread))
        #expect(set.dueAt >= at.addingTimeInterval(60), "never due before the send: \(set.dueAt)")

        let report = f.store.runSchedulers(now: set.dueAt.addingTimeInterval(60))
        #expect(report.firedReminders.contains(set.id), "a message that came before the send is not a reply to it")
        #expect(!report.satisfiedReminders.contains(set.id))
    }

    @Test func undoingTheScheduleDropsItsReminder() async throws {
        let f = ComposeFixture()
        let at = fixedNow.addingTimeInterval(7_200)
        let (thread, draft, before) = try await scheduleReplyWithReminder(f, at: at)
        #expect(await f.run(.undo))
        #expect(await f.draftRow(draft)?.status == .editing)
        await eventuallyAsync { await pendingReminders(f).isEmpty }
        #expect(await reminder(f, thread) == before)
        #expect(!f.postedToasts.contains { $0.hasPrefix("Reminder set for") })
    }

    // Gone from Gmail elsewhere: the store marks it discarded, but another device or Gmail may have sent it
    @Test func aScheduledReplyThatLeftGmailElsewhereKeepsItsReminder() async throws {
        let f = ComposeFixture()
        let at = fixedNow.addingTimeInterval(7_200)
        let (thread, draft, before) = try await scheduleReplyWithReminder(f, at: at)
        let ended = f.compose.endedSendReminderFollowers
        try await f.store.discardDraft(draft)
        let outcome = try await f.store.draftOutcome(draft)
        #expect(outcome == .discarded)
        await soon { f.compose.endedSendReminderFollowers > ended }
        await f.compose.settle()

        await eventuallyAsync { let now = await reminder(f, thread); return now?.kind == .ifNoReply && now != before }
        #expect(await pendingReminders(f).isEmpty)
    }

    // Deleted on this Mac: the follower sees the row go and drops the reminder itself
    @Test func aScheduledReplyDeletedHereDropsItsReminder() async throws {
        let f = ComposeFixture()
        let at = fixedNow.addingTimeInterval(7_200)
        let (thread, draft, before) = try await scheduleReplyWithReminder(f, at: at)
        let ended = f.compose.endedSendReminderFollowers
        f.compose.discardedHere.insert(draft)
        try await f.store.discardDraft(draft)
        await soon { f.compose.endedSendReminderFollowers > ended }
        await f.compose.settle()

        let after = await reminder(f, thread)
        #expect(after == before, "no reminder for a message that was never sent")
        #expect(await pendingReminders(f).isEmpty)
        #expect(!f.postedToasts.contains { $0.hasPrefix("Sent.") })
        #expect(!f.postedToasts.contains { $0.hasPrefix("Reminder set for") })
        let report = f.store.runSchedulers(now: at.addingTimeInterval(86_400 * 4))
        #expect(!report.sent.contains(draft), "the deleted message never goes out")
    }

    @Test func deletingAScheduledNewMessageWithAReminderNeverReportsItSent() async throws {
        let f = ComposeFixture()
        await f.loaded()
        #expect(await f.run(.compose))
        let session = try #require(f.compose.windowSession)
        await session.settle()
        session.to.text = "dana@acme.example,"
        session.subject = "Plan"
        session.updateBody(doc("Later, with a nudge"))
        #expect(f.compose.remind(from: session))
        let picker = try #require(f.timePicker)
        #expect(picker.chooseNumber(1))
        #expect(session.pendingReminder?.kind == .ifNoReply)
        let at = fixedNow.addingTimeInterval(7_200)
        await f.compose.schedule(session, at: at)
        let draft = try #require(session.draftKey)
        await eventuallyAsync { await pendingReminders(f).contains { $0.draft == draft } }
        let ended = f.compose.endedSendReminderFollowers

        let reopening = await f.compose.openDraft(draft).value
        let reopened = try #require(reopening)
        await reopened.settle()
        #expect(reopened.draftStatus == .scheduled)
        _ = f.compose.discard(reopened)
        f.discardGate.release()
        await soon { f.recorder.calls.contains("discardDraft") }
        await f.compose.settle()
        let row = await f.draftRow(draft)
        #expect(row == nil)
        await soon { f.compose.endedSendReminderFollowers > ended }
        await f.compose.settle()

        #expect(await pendingReminders(f).isEmpty)
        #expect(!f.postedToasts.contains { $0.hasPrefix("Sent.") }, "a deleted message is never reported sent")
        #expect(f.store.sentMessages.isEmpty)
    }
}
