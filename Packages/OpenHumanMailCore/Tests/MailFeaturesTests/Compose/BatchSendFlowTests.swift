import Foundation
import MailActions
import MailFakes
import MailModel
import OpenHumanCore
import Synchronization
import Testing
@testable import MailFeatures

@MainActor
final class SendNowAnswers {
    var asked: [ScheduledSendNowQuestion] = []
    let answer: Bool

    init(_ answer: Bool) { self.answer = answer }

    var platform: SystemPlatform {
        var platform = SystemPlatform.inert()
        platform.confirmSendScheduledNow = { [self] question in
            asked.append(question)
            return answer
        }
        return platform
    }
}

/// A clock the test moves by hand.
final class MovingClock: Sendable {
    private let time = Mutex(fixedNow)
    var now: Date { time.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { time.withLock { $0 = $0.addingTimeInterval(seconds) } }
}

/// What the Undo entry for a batch looked like at each moment a draft was handed to the send queue.
@MainActor
final class BatchUndoProbe {
    var expiries: [Date?] = []

    func look(_ undo: UndoCoordinator) {
        let entry = undo.nextUndo.flatMap { String(localized: $0.title).hasPrefix("Sending ") ? $0 : nil }
        expiries.append(entry?.expiresAt)
    }
}

@MainActor
@Suite(.serialized) struct BatchSendFlowTests {
    static let home = AccountID(2)

    /// Conversations with no draft, scheduled send or reminder yet, each with the message a reply answers.
    private func freshThreads(_ f: ComposeFixture, account: AccountID = ComposeFixture.work,
                              count: Int) async throws -> [(thread: ThreadKey, message: MessageKey)] {
        let rows = try await f.store.threadPage(.system(.allMail), account: account, after: nil, limit: 1_000).rows
        var found: [(thread: ThreadKey, message: MessageKey)] = []
        for row in rows where row.draftCount == 0 && row.scheduledSendAt == nil && row.reminderAt == nil {
            guard let detail = await ComposeManager.first(f.store.threadDetail(row.id)) ?? nil,
                  let last = detail.messages.last else { continue }
            found.append((row.id, last.id))
            if found.count == count { break }
        }
        try #require(found.count == count)
        return found
    }

    private func makeDraft(_ f: ComposeFixture, _ target: (thread: ThreadKey, message: MessageKey),
                           to: String = "someone@else.example", subject: String) async throws -> DraftSummary {
        let content = DraftFields(to: [EmailAddress(name: nil, email: to)], subject: subject,
                                  bodyHTML: "<p>Here are the notes from today.</p>",
                                  bodyText: "Here are the notes from today.")
        let (key, _) = try await f.store.createDraft(DraftInput(account: target.thread.account, mode: .reply,
                                                                replyTo: target.message, content: content))
        return try #require(await f.draftRow(key))
    }

    private func drafts(_ f: ComposeFixture, count: Int, account: AccountID = ComposeFixture.work) async throws -> [DraftSummary] {
        var made: [DraftSummary] = []
        for (index, target) in try await freshThreads(f, account: account, count: count).enumerated() {
            made.append(try await makeDraft(f, target, subject: "Batch \(account.rawValue)-\(index + 1)"))
        }
        return made
    }

    private func reminder(_ f: ComposeFixture, _ thread: ThreadKey) async -> ReminderItem? {
        do {
            for try await items in f.store.reminders(thread.account) { return items.first { $0.thread == thread } }
        } catch {}
        return nil
    }

    private func pendingReminders(_ f: ComposeFixture) async -> [PendingSendReminder] {
        (try? await f.store.get(ComposeSettings.pendingSendReminders)) ?? []
    }

    private func letThemGo(_ f: ComposeFixture) async {
        f.heldGate.release()
        f.store.completeHeldSends()
        await f.settled()
    }

    private func sent(_ f: ComposeFixture) -> [DraftKey] { f.store.sentMessages.map(\.draft) }

    @Test func validDraftsGoTogetherUnderOneUndoEntry() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let made = try await drafts(f, count: 3)
        let entriesBefore = f.env.undo?.stack.count ?? 0
        let start = await f.compose.sendBatch(made, reminders: nil)
        #expect(start.queued == made.map(\.id) && start.failed.isEmpty && start.batch != nil)
        #expect(f.store.heldSendCount == 3 && f.compose.heldSendCount == 3 && f.compose.hasQuitWork)
        #expect((f.env.undo?.stack.count ?? 0) == entriesBefore + 1, "one entry for the whole batch")
        #expect(f.env.undo?.stack.last.map { String(localized: $0.title) } == "Sending 3 drafts…")
        #expect(f.compose.sending.filter { made.map(\.id).contains($0.draft) }.count == 3)
        #expect(f.env.status.sendingLine == "Sending 3 drafts…", "the same word as the Undo toast")
        #expect(sent(f).isEmpty, "nothing leaves during the undo window")

        await letThemGo(f)
        #expect(Set(sent(f)) == Set(made.map(\.id)))
        await f.posted("Sending 3 drafts…", "Sent 3 drafts.")
        #expect(f.compose.heldSendCount == 0 && f.compose.lastBatchFailures.isEmpty)
        #expect(!f.toasts.contains { $0.hasPrefix("Sending ") }, "the Undo toast goes once the batch is out")
    }

    @Test func oneUndoBringsTheWholeBatchBack() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let made = try await drafts(f, count: 3)
        await f.compose.sendBatch(made, reminders: nil)
        await f.env.undo?.undoLast()
        for draft in made { #expect(await f.draftRow(draft.id)?.status == .editing) }
        #expect(f.store.heldSendCount == 0 && f.compose.heldSendCount == 0)
        #expect(!f.compose.sending.contains { made.map(\.id).contains($0.draft) })
        await f.posted("Not sent. The 3 drafts are back in Drafts.")

        await letThemGo(f)
        #expect(sent(f).isEmpty)
        #expect(!f.postedToasts.contains { $0.hasPrefix("Sent ") })
    }

    @Test func aTransportFailureStaysInDraftsAndCanBeRetried() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let made = try await drafts(f, count: 3)
        let failing = made[1].id
        f.store.failDelivery(of: failing)
        await f.compose.sendBatch(made, reminders: nil)
        await letThemGo(f)
        #expect(Set(sent(f)) == [made[0].id, made[2].id])
        #expect(await f.draftRow(failing)?.status == .failed, "the draft that failed is still there")
        await f.posted("2 of 3 sent. “Batch 1-2” is still in Drafts.")
        #expect(!f.toasts.contains { $0.hasPrefix("Sending ") }, "no Undo next to the result")
        #expect(f.env.undo?.stack.contains { String(localized: $0.title) == "Sending 3 drafts…" } == false)
        #expect(f.compose.lastBatchFailures == [failing])
        #expect(f.compose.sending.first { $0.draft == failing }?.state == .failed)

        await f.compose.retryBatch([failing], reminders: nil)
        f.store.completeHeldSends()
        await f.compose.settle()
        #expect(sent(f).last == failing)
        await f.posted("Sent 1 draft.")
    }

    @Test func aDraftThatCannotStartIsReportedAndTheRestGo() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let made = try await drafts(f, count: 3)
        f.recorder.failSend(of: made[0].id, with: .unavailable("injected failure"))
        let start = await f.compose.sendBatch(made, reminders: nil)
        #expect(start.failed == [made[0].id] && start.queued == [made[1].id, made[2].id])
        #expect(f.env.undo?.stack.last.map { String(localized: $0.title) } == "Sending 2 drafts…")
        #expect(await f.draftRow(made[0].id)?.status == .editing)
        await letThemGo(f)
        #expect(Set(sent(f)) == [made[1].id, made[2].id])
        await f.posted("2 of 3 sent. “Batch 1-1” is still in Drafts.")
        #expect(f.compose.lastBatchFailures == [made[0].id])
    }

    @Test func aFailedDraftWithALongSubjectIsCountedNotNamed() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let targets = try await freshThreads(f, count: 3)
        var made: [DraftSummary] = []
        for (index, target) in targets.enumerated() {
            made.append(try await makeDraft(f, target, subject: "Thursday project notes \(index + 1): agenda and next steps"))
        }
        f.store.failDelivery(of: made[2].id)
        await f.compose.sendBatch(made, reminders: nil)
        await letThemGo(f)
        await f.posted("2 of 3 sent. 1 is still in Drafts.")
    }

    @Test func draftsFromTwoAccountsEachGoFromTheirOwnAccount() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let work = try await drafts(f, count: 2)
        let home = try await drafts(f, count: 1, account: Self.home)
        await f.compose.sendBatch([work[0], home[0], work[1]], reminders: nil)
        #expect(f.recorder.calls.filter { $0 == "send" }.count == 3)
        await letThemGo(f)
        let messages = f.store.sentMessages
        #expect(messages.map(\.draft) == [work[0].id, work[1].id, home[0].id], "grouped by account")
        #expect(messages.map(\.account) == [ComposeFixture.work, ComposeFixture.work, Self.home])
        await f.posted("Sent 3 drafts.")
    }

    @Test func withRemindersOnEachConversationGetsAnIfNoReplyReminder() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let made = try await drafts(f, count: 2)
        let rule = SentMailReminderRule(enabled: true)
        await f.compose.sendBatch(made, reminders: rule)
        let pending = await pendingReminders(f)
        #expect(pending.count == 2, "kept across a relaunch until the sends go out")
        let threads = try made.map { try #require($0.thread) }
        for thread in threads { #expect(await reminder(f, thread) == nil) }
        await letThemGo(f)
        for thread in threads { await eventuallyAsync { await reminder(f, thread)?.kind == .ifNoReply } }
        await eventuallyAsync { await pendingReminders(f).isEmpty }
        #expect((try? await f.store.get(AppSettings.autoRemindExternal)) == false, "the setting isn't touched")
    }

    @Test func withRemindersOffForTheBatchNoneAreSetAndTheSettingStaysOn() async throws {
        let f = ComposeFixture()
        try await f.store.set(AppSettings.autoRemindExternal, true)
        await f.loaded()
        let made = try await drafts(f, count: 2)
        await f.compose.sendBatch(made, reminders: nil)
        #expect(await pendingReminders(f).isEmpty)
        await letThemGo(f)
        await f.posted("Sent 2 drafts.")
        for thread in try made.map({ try #require($0.thread) }) { #expect(await reminder(f, thread) == nil) }
        #expect(!f.postedToasts.contains { $0.hasPrefix("Reminder set for") })
        #expect((try? await f.store.get(AppSettings.autoRemindExternal)) == true)
    }

    @Test func fromTheDraftsListTheConfirmationSendsWhatCanGoAndKeepsTheRestChecked() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let made = try await drafts(f, count: 3)
        let scheduledAt = fixedNow.addingTimeInterval(86_400)
        try await f.store.scheduleSend(made[2].id, at: scheduledAt)
        f.router.go(to: .system(.drafts))
        await eventually(timeout: .seconds(15)) {
            f.router.active?.location == .system(.drafts) && f.router.list?.state == .loaded
        }
        let state = try #require(f.router.active)
        let threads = try made.map { try #require($0.thread) }
        for thread in threads { state.selection.toggle(thread) }
        let hints = HintBarModel(router: f.router)
        #expect(hints.hints.first?.action == .sendDrafts && hints.hints.first?.title == "Send 3 drafts",
                "the hint bar shows ⌘↵ while drafts are checked")

        #expect(await f.run(.sendDrafts))
        guard case .batchSend(let model) = f.env.overlays.overlay else {
            Issue.record("the confirmation isn't shown")
            return
        }
        #expect(model.count == 2 && model.title == "Send 2 drafts?")
        #expect(model.summary == "To someone@else.example. 1 won't be sent.")
        #expect(model.plan.skipped.map(\.reason) == [.scheduled(scheduledAt)])
        #expect(model.skippedTitle == "Staying in Drafts (1)")
        let hold = AppSettings.undoSendHold((try? await f.store.get(AppSettings.undoSendSeconds)) ?? 10)
        #expect(model.undoNote == "You can undo the whole batch for \(hold) seconds after sending.")
        #expect(!model.remindersOn, "the reminder setting is off by default")

        await model.confirm()?.value
        #expect(!f.env.overlays.isShowing)
        #expect(state.selection.checked == [threads[2]], "the skipped draft stays checked")
        #expect(f.store.heldSendCount == 2)
        await letThemGo(f)
        #expect(Set(sent(f)) == [made[0].id, made[1].id])
        let kept = await f.draftRow(made[2].id)
        #expect(kept?.status == .scheduled && kept?.sendAt == scheduledAt, "the scheduled draft keeps its schedule")
    }

    @Test func pacingStartsPastTheThresholdAndAddsAPausePerChunk() {
        let pacing = BatchSendPacing()
        #expect(pacing == BatchSendPacing(threshold: 25, chunkSize: 10, pause: .seconds(5)))
        #expect((0..<25).allSatisfy { pacing.extraHold(at: $0, of: 25) == .zero }, "25 go together")
        #expect(pacing.extraHold(at: 9, of: 26) == .zero && pacing.extraHold(at: 10, of: 26) == .seconds(5))
        #expect(pacing.extraHold(at: 25, of: 26) == .seconds(10))
        #expect(BatchSendPacing(threshold: 1, chunkSize: 0).extraHold(at: 5, of: 9) == .zero)
    }

    @Test func aLargeBatchGoesOutInChunksUnderOneUndoEntryAndOneNotice() async throws {
        let f = ComposeFixture()
        f.compose.batchPacing = BatchSendPacing(threshold: 3, chunkSize: 2, pause: .seconds(4))
        await f.loaded()
        let made = try await drafts(f, count: 5)
        let entriesBefore = f.env.undo?.stack.count ?? 0
        let start = await f.compose.sendBatch(made, reminders: nil)
        let id = try #require(start.batch)
        let hold = Double(AppSettings.undoSendHold((try? await f.store.get(AppSettings.undoSendSeconds)) ?? 10))
        let offsets = f.compose.batches[id]?.items.map { $0.token.sendAfter.timeIntervalSince(fixedNow) }
        let ends = hold + ComposeManager.batchHoldGrace
        #expect(offsets == [ends, ends, ends + 4, ends + 4, ends + 8], "two at a time, four seconds apart")
        #expect((f.env.undo?.stack.count ?? 0) == entriesBefore + 1)
        #expect(f.env.undo?.stack.last.map { String(localized: $0.title) } == "Sending 5 drafts…")

        await letThemGo(f)
        #expect(Set(sent(f)) == Set(made.map(\.id)))
        await f.posted("Sent 5 drafts.")
        #expect(f.postedToasts.filter { $0.hasPrefix("Sent ") }.count == 1, "one notice for the whole batch")
    }

    @Test func aBatchUpToTheThresholdIsNotSpreadOut() async throws {
        let f = ComposeFixture()
        f.compose.batchPacing = BatchSendPacing(threshold: 3, chunkSize: 1, pause: .seconds(4))
        await f.loaded()
        let made = try await drafts(f, count: 3)
        let id = try #require(await f.compose.sendBatch(made, reminders: nil).batch)
        let sendAfter = Set(f.compose.batches[id]?.items.map(\.token.sendAfter) ?? [])
        #expect(sendAfter.count == 1)
        await letThemGo(f)
    }

    private func scheduledDraft(_ f: ComposeFixture) async throws -> (draft: DraftSummary, thread: ThreadKey, at: Date) {
        let draft = try #require(try await drafts(f, count: 1).first)
        let at = fixedNow.addingTimeInterval(86_400)
        try await f.store.scheduleSend(draft.id, at: at)
        return (draft, try #require(draft.thread), at)
    }

    @Test func sendNowNamesTheScheduledTimeAndUndoPutsTheScheduleBack() async throws {
        let answers = SendNowAnswers(true)
        let f = ComposeFixture(platform: answers.platform)
        await f.loaded()
        let (draft, thread, at) = try await scheduledDraft(f)
        let start = try #require(await f.compose.sendScheduledNow(in: thread))
        let when = f.compose.formatSendAt(at)
        let question = try #require(answers.asked.first)
        #expect(answers.asked.count == 1 && question.scheduledFor == when)
        #expect(question.message.hasPrefix("“Batch 1-1” to ") && question.message.contains("scheduled for \(when)."))
        #expect(start.queued == [draft.id] && f.store.heldSendCount == 1)
        #expect(f.env.undo?.stack.last.map { String(localized: $0.title) }?.hasPrefix("Sending to ") == true)

        await f.env.undo?.undoLast()
        let back = await f.draftRow(draft.id)
        #expect(back?.status == .scheduled && back?.sendAt == at, "the schedule is back")
        await f.posted("Not sent. It's scheduled for \(when) again.")
        await letThemGo(f)
        #expect(sent(f).isEmpty)
    }

    @Test func sendNowGoesOnceConfirmed() async throws {
        let f = ComposeFixture(platform: SendNowAnswers(true).platform)
        await f.loaded()
        let (draft, thread, _) = try await scheduledDraft(f)
        await f.compose.sendScheduledNow(in: thread)
        await letThemGo(f)
        #expect(sent(f) == [draft.id])
        await f.posted("Sent.")
        #expect(f.compose.heldSendCount == 0)
    }

    @Test func sendNowCancelledKeepsTheScheduleAndWritesNothing() async throws {
        let answers = SendNowAnswers(false)
        let f = ComposeFixture(platform: answers.platform)
        await f.loaded()
        let (draft, thread, at) = try await scheduledDraft(f)
        let callsBefore = f.recorder.calls
        #expect(await f.compose.sendScheduledNow(in: thread) == nil)
        #expect(answers.asked.count == 1)
        #expect(f.recorder.calls == callsBefore, "nothing is unscheduled or sent")
        let kept = await f.draftRow(draft.id)
        #expect(kept?.status == .scheduled && kept?.sendAt == at)
    }

    @Test func quittingDuringTheUndoWindowSendsTheBatch() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let made = try await drafts(f, count: 2)
        await f.compose.sendBatch(made, reminders: nil)
        #expect(f.compose.heldSendCount == 2)
        await f.compose.prepareForQuit()
        #expect(Set(sent(f)) == Set(made.map(\.id)) && f.compose.heldSendCount == 0)
        f.heldGate.release()
        await f.compose.settle()
        await f.posted("Sent 2 drafts.")
    }

    @Test func aSlowQueueStillGivesTheWholeUndoWindowFromWhenUndoAppears() async throws {
        let clock = MovingClock()
        let f = ComposeFixture(now: { clock.now })
        await f.loaded()
        let made = try await drafts(f, count: 4)
        let hold = TimeInterval(AppSettings.undoSendHold((try? await f.store.get(AppSettings.undoSendSeconds)) ?? 10))
        let undo = try #require(f.env.undo)
        let probe = BatchUndoProbe()
        // Each draft takes three seconds to queue, so queuing the batch takes longer than the undo window. Not six: the
        // fixture's six-second sleep is the discard window
        f.recorder.afterSending { _ in
            await probe.look(undo)
            clock.advance(3)
        }
        let start = await f.compose.sendBatch(made, reminders: nil)
        #expect(start.queued == made.map(\.id) && start.failed.isEmpty)
        #expect(f.recorder.calls.filter { $0 == "send" }.count == 4)
        let expiry = try #require(probe.expiries.compactMap { $0 }.first, "Undo is up before the first draft is queued")
        #expect(expiry == fixedNow.addingTimeInterval(hold), "the whole window, from the moment Undo appears")
        #expect(probe.expiries.count == 4 && probe.expiries.allSatisfy { $0 == expiry },
                "the same Undo is up at every draft, from the first")
        let id = try #require(start.batch)
        let sendAfter = f.compose.batches[id]?.items.map(\.token.sendAfter) ?? []
        let ends = expiry.addingTimeInterval(ComposeManager.batchHoldGrace)
        #expect(sendAfter.count == 4 && sendAfter.allSatisfy { abs($0.timeIntervalSince(ends)) < 0.001 },
                "every hold ends a short grace after Undo goes, so a last-moment Undo reaches the store")
        await letThemGo(f)
        #expect(Set(sent(f)) == Set(made.map(\.id)))
        await f.posted("Sending 4 drafts…", "Sent 4 drafts.")
    }

    @Test func undoWhileDraftsAreStillQueuingStopsTheRestAndBringsEveryOneBack() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let made = try await drafts(f, count: 3)
        let checkpoint = Checkpoint()
        f.recorder.holdSends(at: checkpoint)
        let sending = Task { await f.compose.sendBatch(made, reminders: nil) }
        // The store has the first draft and the queue has not answered yet
        await checkpoint.arrived()
        #expect(f.env.undo?.nextUndo.map { String(localized: $0.title) } == "Sending 3 drafts…",
                "Undo is up while queuing")
        let undoing = Task { await f.env.undo?.undoLast() }
        await eventually { f.compose.batches.values.contains { $0.undone } }
        checkpoint.release()
        let start = await sending.value
        await undoing.value

        #expect(start.queued == [made[0].id], "nothing is queued after Undo")
        #expect(f.recorder.calls.filter { $0 == "send" }.count == 1)
        #expect(f.recorder.calls.filter { $0 == "cancelSend" }.count == 1, "the draft queued so far is cancelled")
        for draft in made { #expect(await f.draftRow(draft.id)?.status == .editing) }
        #expect(f.store.heldSendCount == 0 && f.compose.heldSendCount == 0)
        await f.posted("Not sent. The 3 drafts are back in Drafts.")

        await letThemGo(f)
        #expect(sent(f).isEmpty)
        #expect(!f.postedToasts.contains { $0.hasPrefix("Sent ") })
    }

    private func batchItems(_ f: ComposeFixture) -> [BatchSend.Item] {
        f.compose.batches.values.first?.items ?? []
    }

    private func holdSend(of key: DraftKey, _ f: ComposeFixture) -> Checkpoint {
        let checkpoint = Checkpoint()
        f.recorder.afterSending { sent in if sent == key { await checkpoint.pass() } }
        return checkpoint
    }

    @Test func undoWhileQueuingCancelsQueuedDraftsBeforeTheirHoldsEnd() async throws {
        let clock = MovingClock()
        let f = ComposeFixture(now: { clock.now })
        await f.loaded()
        let made = try await drafts(f, count: 3)
        let checkpoint = holdSend(of: made[1].id, f)
        let sending = Task { await f.compose.sendBatch(made, reminders: nil) }
        // The first draft is queued and held; the second is with a slow queue
        await checkpoint.arrived()
        let undoing = Task { await f.env.undo?.undoLast() }
        await eventually { batchItems(f).first?.state == .cancelled }
        // The first draft's hold ends while the second is still being queued
        clock.advance(13)
        f.heldGate.release()
        checkpoint.release()
        let start = await sending.value
        await undoing.value

        #expect(start.queued == [made[0].id, made[1].id], "nothing is queued after Undo")
        #expect(f.recorder.calls.filter { $0 == "cancelSend" }.count == 2)
        for draft in made { #expect(await f.draftRow(draft.id)?.status == .editing) }
        #expect(f.store.heldSendCount == 0)
        await f.posted("Not sent. The 3 drafts are back in Drafts.")
        await letThemGo(f)
        #expect(sent(f).isEmpty)
        #expect(!f.postedToasts.contains { $0.hasPrefix("Too late") || $0.hasPrefix("Sent ") })
    }

    @Test func undoWhileQueuingCancelsADraftMarkedSendingThatTheQueueHasNotTaken() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let made = try await drafts(f, count: 3)
        let checkpoint = holdSend(of: made[1].id, f)
        let sending = Task { await f.compose.sendBatch(made, reminders: nil) }
        await checkpoint.arrived()
        // The first draft's hold has ended, but the send queue has not taken it
        f.heldGate.release()
        await eventually { batchItems(f).first?.state == .sending }
        let undoing = Task { await f.env.undo?.undoLast() }
        await eventually { batchItems(f).first?.state == .cancelled }
        checkpoint.release()
        _ = await sending.value
        await undoing.value

        for draft in made { #expect(await f.draftRow(draft.id)?.status == .editing) }
        await f.posted("Not sent. The 3 drafts are back in Drafts.")
        await letThemGo(f)
        #expect(sent(f).isEmpty)
    }

    @Test func undoWhileQueuingSaysWhichDraftsTheQueueHadAlreadyTaken() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let made = try await drafts(f, count: 3)
        let checkpoint = holdSend(of: made[1].id, f)
        let sending = Task { await f.compose.sendBatch(made, reminders: nil) }
        await checkpoint.arrived()
        f.heldGate.release()
        await eventually { batchItems(f).first?.state == .sending }
        // The drainer takes the first draft just before Undo reaches it
        let store = f.store
        let first = made[0].id
        f.recorder.beforeCancellingSends { token in if token.draft == first { _ = try? await store.sendNow(token) } }
        let undoing = Task { await f.env.undo?.undoLast() }
        await eventually { f.recorder.calls.contains("cancelSend") }
        checkpoint.release()
        _ = await sending.value
        await undoing.value

        #expect(await f.draftRow(made[1].id)?.status == .editing)
        #expect(await f.draftRow(made[2].id)?.status == .editing)
        await f.posted("2 back in Drafts. Too late for 1.")
        await f.settled()
        #expect(sent(f) == [made[0].id])
    }

    @Test func undoCancelsADraftQueuedWhileTheFirstCancelsAreUnderWay() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let made = try await drafts(f, count: 3)
        let checkpoint = holdSend(of: made[1].id, f)
        let sending = Task { await f.compose.sendBatch(made, reminders: nil) }
        // The first draft is held; the second is with a slow queue
        await checkpoint.arrived()
        // The second draft's send returns while the first is being cancelled, and queuing stops on the Undo before
        // that cancel is done
        let first = made[0].id
        let compose = f.compose
        f.recorder.beforeCancellingSends { token in
            guard token.draft == first else { return }
            checkpoint.release()
            await eventually { compose.batches.values.first?.queuing == false }
        }
        let undoing = Task { await f.env.undo?.undoLast() }
        let start = await sending.value
        await undoing.value

        #expect(start.queued == [made[0].id, made[1].id], "nothing is queued after Undo")
        #expect(f.recorder.calls.filter { $0 == "cancelSend" }.count == 2, "the draft queued meanwhile is cancelled")
        for draft in made { #expect(await f.draftRow(draft.id)?.status == .editing) }
        #expect(f.store.heldSendCount == 0 && f.compose.heldSendCount == 0)
        await f.posted("Not sent. The 3 drafts are back in Drafts.")
        await letThemGo(f)
        #expect(sent(f).isEmpty)
        #expect(!f.postedToasts.contains { $0.hasPrefix("Sent ") || $0.hasPrefix("Too late") })
    }

    @Test func undoCancellingADraftMarkedSendingDoesNotReportItAsFailed() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let made = try await drafts(f, count: 2)
        // The second draft's queue call is under way when Undo comes, and then fails
        f.recorder.failSend(of: made[1].id, with: .unavailable("injected failure"))
        let checkpoint = Checkpoint()
        let second = made[1].id
        f.recorder.beforeSending { key in if key == second { await checkpoint.pass() } }
        let sending = Task { await f.compose.sendBatch(made, reminders: nil) }
        await checkpoint.arrived()
        // The first draft's hold has ended, but the send queue has not taken it
        f.heldGate.release()
        await eventually { batchItems(f).first?.state == .sending }
        // Queuing ends while the first draft is cancelled, and its follower sees it back in Drafts before Undo hears
        // back from the store
        let compose = f.compose
        f.recorder.beforeCancellingSends { _ in
            checkpoint.release()
            await eventually { compose.batches.values.first?.queuing == false }
        }
        f.recorder.afterCancellingSends { _ in
            await eventually { compose.batches.isEmpty || compose.batches.values.first?.unfollowed.isEmpty == false }
        }
        let undoing = Task { await f.env.undo?.undoLast() }
        let start = await sending.value
        await undoing.value

        #expect(start.queued == [made[0].id] && start.failed == [made[1].id])
        #expect(await f.draftRow(made[0].id)?.status == .editing)
        await f.posted("Not sent. The draft is back in Drafts.")
        #expect(f.compose.lastBatchFailures == [made[1].id], "Retry would not send the draft Undo brought back")
        #expect(!f.postedToasts.contains("Couldn't send 2 drafts. They stay in Drafts."))
        await letThemGo(f)
        #expect(sent(f).isEmpty)
    }

    @Test func quitWhileQueuingStopsTheBatchAndLeavesTheRestInDrafts() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let made = try await drafts(f, count: 3)
        let checkpoint = holdSend(of: made[0].id, f)
        let sending = Task { await f.compose.sendBatch(made, reminders: nil) }
        // The first draft is with the queue and nothing is held yet
        await checkpoint.arrived()
        #expect(f.compose.hasQuitWork, "quitting waits for the draft being queued")
        let quitting = Task { await f.compose.prepareForQuit() }
        await eventually { f.compose.batches.values.contains { $0.stopped } }
        checkpoint.release()
        await quitting.value
        let start = await sending.value

        #expect(start.queued == [made[0].id], "nothing is queued after Quit")
        #expect(f.store.heldSendCount == 0, "nothing is left to go out on the next launch")
        #expect(sent(f) == [made[0].id], "the draft already queued goes now, as any held send does on quit")
        #expect(await f.draftRow(made[1].id)?.status == .editing)
        #expect(await f.draftRow(made[2].id)?.status == .editing)
        await letThemGo(f)
        #expect(sent(f) == [made[0].id])
    }

    @Test func theUndoGoesOnceTheWindowPassesWhileDraftsAreStillQueuing() async throws {
        let clock = MovingClock()
        let f = ComposeFixture(now: { clock.now })
        await f.loaded()
        let made = try await drafts(f, count: 3)
        let undo = try #require(f.env.undo)
        let offered = Mutex<[Bool]>([])
        f.recorder.afterSending { _ in
            let up = await MainActor.run { undo.stack.contains { String(localized: $0.title).hasPrefix("Sending ") } }
            offered.withLock { $0.append(up) }
            clock.advance(11)
        }
        await f.compose.sendBatch(made, reminders: nil)
        #expect(offered.withLock { $0 } == [true, false, false], "the Undo goes as the window passes")
        #expect(!f.toasts.contains { $0.hasPrefix("Sending ") }, "even while the drafts are still held")
        await letThemGo(f)
        #expect(Set(sent(f)) == Set(made.map(\.id)))
    }

    @Test func aBatchThatFailsAtOnceShowsOnlyTheError() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let made = try await drafts(f, count: 2)
        for draft in made { f.recorder.failSend(of: draft.id, with: .unavailable("injected failure")) }
        let start = await f.compose.sendBatch(made, reminders: nil)
        #expect(start.failed == made.map(\.id) && start.batch == nil)
        await f.posted("Couldn't send 2 drafts.")
        #expect(!f.postedToasts.contains { $0.hasPrefix("Sending ") })
        #expect(f.env.undo?.stack.contains { String(localized: $0.title).hasPrefix("Sending ") } == false)
    }

    @Test func undoWhileQueuingAfterEverySendFailedCountsTheDraftsNotQueued() async throws {
        let f = ComposeFixture()
        await f.loaded()
        let made = try await drafts(f, count: 3)
        for draft in made.prefix(2) { f.recorder.failSend(of: draft.id, with: .unavailable("injected failure")) }
        // The second draft's queue call is under way when Undo comes, and then fails
        let checkpoint = Checkpoint()
        let second = made[1].id
        f.recorder.beforeSending { key in if key == second { await checkpoint.pass() } }
        let sending = Task { await f.compose.sendBatch(made, reminders: nil) }
        await checkpoint.arrived()
        let undoing = Task { await f.env.undo?.undoLast() }
        await eventually { f.compose.batches.values.contains { $0.undone } }
        checkpoint.release()
        let start = await sending.value
        await undoing.value

        #expect(start.failed == [made[0].id, made[1].id] && start.queued.isEmpty)
        for draft in made { #expect(await f.draftRow(draft.id)?.status == .editing) }
        await f.posted("Couldn't send 2 drafts.", "Not sent. The draft is back in Drafts.")
        #expect(sent(f).isEmpty)
    }
}
