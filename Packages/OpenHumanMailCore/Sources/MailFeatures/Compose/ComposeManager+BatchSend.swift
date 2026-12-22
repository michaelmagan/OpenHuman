import Foundation
import MailActions
import MailModel
import OpenHumanCore

/// Checked drafts sent together from the Drafts list: one undo entry holds every send in the batch, each draft goes
/// out from its own account through the held-send window, and one notice reports what went out and what stayed.
struct BatchSend {
    enum Kind: Equatable {
        /// Checked drafts from the Drafts list. Reminders off is the person's choice, so the AI catch-up skips them
        case checked
        /// One scheduled draft sent before its time. Undo puts its schedule back
        case scheduledNow(at: Date, condition: SendLaterCondition)
    }

    enum State: Equatable {
        case held
        case sending
        case cancelled
        case sent
        case failed(String?)
        case gone
    }

    struct Item {
        let id: UUID
        let draft: DraftSummary
        let token: SendToken
        var reminder: PendingSendReminder?
        var state: State = .held
    }

    struct Failure: Equatable {
        let draft: DraftSummary
        let detail: String?
    }

    var kind: Kind = .checked
    var items: [Item] = []
    var failedAtStart: [Failure] = []
    var reminders: SentMailReminderRule?
    var undoEntry: UndoCoordinator.Entry.ID?
    /// The drafts are still being handed to the send queue; the Undo entry is already up
    var queuing = false
    /// Undo came while queuing: the drafts not queued yet stay in Drafts
    var undone = false
    /// The app is quitting: the drafts not queued yet stay in Drafts
    var stopped = false
    /// An Undo is cancelling the queued drafts; the batch is reported once it has finished
    var undoing = false
    /// Drafts whose send Undo is cancelling. The store puts a cancelled draft back to editing, which its follower
    /// must not read as a failed send
    var cancelling: Set<UUID> = []
    /// Drafts whose follower stopped on that row while their cancel was under way; followed again if it is refused
    var unfollowed: Set<UUID> = []
    /// When the Undo window ends, on the clock the holds run from
    var undoEnds: Date?
    /// Drafts left in Drafts because Undo or Quit came before they were queued
    var notQueued = 0
    /// An Undo or a Quit waiting for queuing to stop. Each is told how many drafts were never queued
    var queueWaiters: [CheckedContinuation<Int, Never>] = []

    var isSettled: Bool {
        !queuing && !undoing && items.allSatisfy { $0.state != .held && $0.state != .sending }
    }

    var failures: [Failure] {
        failedAtStart + items.compactMap { item in
            if case .failed(let detail) = item.state { Failure(draft: item.draft, detail: detail) } else { nil }
        }
    }

    var sentCount: Int { items.count { $0.state == .sent } }
}

/// How a large batch is spread out: past `threshold` drafts, each chunk of `chunkSize` is held `pause` longer than the
/// one before, so the send queue and the provider's rate limits get a few at a time. The batch keeps one undo entry,
/// which ends with the first chunk's window.
public struct BatchSendPacing: Sendable, Equatable {
    public var threshold: Int
    public var chunkSize: Int
    public var pause: Duration

    public init(threshold: Int = 25, chunkSize: Int = 10, pause: Duration = .seconds(5)) {
        self.threshold = threshold
        self.chunkSize = chunkSize
        self.pause = pause
    }

    /// The extra hold for the draft queued at `index` in a batch of `count`.
    public func extraHold(at index: Int, of count: Int) -> Duration {
        guard count > threshold, chunkSize > 0, index > 0 else { return .zero }
        return pause * (index / chunkSize)
    }
}

/// The question asked before a scheduled draft goes out ahead of its time.
public struct ScheduledSendNowQuestion: Sendable, Equatable {
    public var subject: String
    public var recipients: String
    public var scheduledFor: String

    public init(subject: String, recipients: String, scheduledFor: String) {
        self.subject = subject
        self.recipients = recipients
        self.scheduledFor = scheduledFor
    }

    public var title: String { String(localized: "Send now?") }

    public var message: String {
        let subject = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        return subject.isEmpty
            ? String(localized: "The draft to \(recipients) is scheduled for \(scheduledFor). It will be sent now instead.")
            : String(localized: "“\(subject)” to \(recipients) is scheduled for \(scheduledFor). It will be sent now instead.")
    }

    public var confirmTitle: String { String(localized: "Send Now") }
}

/// What came back from starting a batch. Sends are still in their undo window when this is returned.
public struct BatchSendStart: Sendable, Equatable {
    public var batch: UUID?
    public var queued: [DraftKey]
    public var failed: [DraftKey]
}

extension ComposeManager {
    func batchSendAction(threads: [ThreadKey]) -> ActionPerformance {
        guard canSend else {
            let title = environment.actions.descriptor(.sendDrafts)?.title ?? String(localized: "Send drafts")
            environment.actions.refuse(.sendDrafts, .unavailable(title))
            return .done
        }
        guard !threads.isEmpty else { return .notHandled }
        return .started(Task { [weak self] in _ = await self?.presentBatchSend(threads: threads) })
    }

    /// Reads the checked rows' drafts, works out which can go and which stay, and shows the confirmation.
    @discardableResult
    public func presentBatchSend(threads: [ThreadKey]) async -> BatchSendModel? {
        guard canSend, !threads.isEmpty else { return nil }
        var drafts: [DraftSummary] = []
        var accounts: [AccountID] = []
        for thread in threads where !accounts.contains(thread.account) { accounts.append(thread.account) }
        for account in accounts {
            drafts += await Self.first(environment.data.drafts(account, review: false)) ?? []
        }
        let open = Set(sessions.filter(\.isOpen).compactMap(\.draftKey))
        let plan = BatchSendPlan.make(rows: threads, drafts: drafts, openInComposer: open,
                                      beingDiscarded: draftKeysBeingDiscarded(among: drafts))
        let rule = await SentMailReminderRule.load(from: environment.settings)
        let undoSeconds = AppSettings.undoSendHold(await Self.read(environment.settings, AppSettings.undoSendSeconds) ?? 10)
        let state = environment.router.active
        let names = Dictionary(environment.router.accounts.map { ($0.id, $0.account.alias ?? $0.account.email) },
                               uniquingKeysWith: { first, _ in first })
        let model = BatchSendModel(plan: plan, remindersOn: rule.enabled, reminderDays: rule.days,
                                   undoSeconds: undoSeconds, accountNames: names,
                                   formatDate: { [weak self] in self?.formatSendAt($0) ?? $0.formatted() }) {
            [weak self, weak state] plan, remindersOn in
            guard let self else { return nil }
            self.environment.overlays.dismiss()
            if let state {
                let checked = Set(threads)
                state.selection.restoreChecked(plan.skipped.compactMap(\.thread).filter(checked.contains))
            }
            var batchRule = rule
            batchRule.enabled = true
            let reminders = remindersOn ? batchRule : nil
            let drafts = self.stillSendable(plan.ready.map(\.draft))
            guard !drafts.isEmpty else { return nil }
            let task = Task { [weak self] in _ = await self?.sendBatch(drafts, reminders: reminders) }
            self.track(task)
            return task
        }
        environment.overlays.presentBatchSend(model)
        return model
    }

    /// Sends each draft through the held-send window, grouped by account in the order given. `reminders` is the rule
    /// for this batch's "remind me if no reply" reminders, or nil for none; the stored setting is not changed.
    @discardableResult
    public func sendBatch(_ drafts: [DraftSummary], reminders: SentMailReminderRule?) async -> BatchSendStart {
        await startBatch(drafts, reminders: reminders, kind: .checked)
    }

    @discardableResult
    func startBatch(_ drafts: [DraftSummary], reminders: SentMailReminderRule?, kind: BatchSend.Kind,
                    keeping reminder: PendingSendReminder? = nil) async -> BatchSendStart {
        var start = BatchSendStart(batch: nil, queued: [], failed: [])
        guard canSend, let commands = environment.commands, !drafts.isEmpty else { return start }
        let seconds = AppSettings.undoSendHold(await Self.read(environment.settings, AppSettings.undoSendSeconds) ?? 10)
        undoSendSeconds = seconds
        let ordered = Self.byAccount(drafts)
        let id = UUID()
        // Why: queuing a large batch can take longer than the undo window. The Undo entry is up before the first draft
        // is queued, and every hold runs from this one moment, so each draft gets the whole window from when Undo
        // appears. Every hold ends a short grace after the Undo expires, so an Undo pressed just before it does still
        // reaches the store while a send call is in flight or the cancels are slow. Drafts queued after that go at
        // once: the batch could have been undone until then. The Undo's expiry and every hold come from this one
        // reading of the clock
        let began = timing.now()
        let deadline = began.addingTimeInterval(TimeInterval(seconds))
        batches[id] = BatchSend(kind: kind, reminders: reminders, queuing: true, undoEnds: deadline)
        // Why: the toast shows once a draft is queued, so a batch that fails at once shows only the error
        let entry = push(Self.batchTitle(kind, ordered, count: ordered.count), .sendBatch(batch: id),
                         expiresAt: deadline, showsToast: false)
        batches[id]?.undoEntry = entry
        for (index, draft) in ordered.enumerated() {
            guard let batch = batches[id], !batch.undone, !batch.stopped else {
                batches[id]?.notQueued = ordered.count - index
                break
            }
            dropBatchUndoOncePast(id)
            let queued = batches[id]?.items.count ?? 0
            let extra = batchPacing.extraHold(at: queued, of: ordered.count) / .seconds(1)
            let ends = began.addingTimeInterval(TimeInterval(seconds) + Self.batchHoldGrace + extra)
            do {
                let hold = Duration.seconds(max(0, ends.timeIntervalSince(timing.now())))
                let token = try await commands.send(draft.id, undoWindow: hold)
                var item = BatchSend.Item(id: UUID(), draft: draft, token: token)
                if let reminders {
                    item.reminder = rememberBatchReminder(draft, rule: reminders)
                } else if let reminder, reminder.draft == draft.id {
                    item.reminder = rememberReminderForSendNow(reminder)
                }
                let until = Date().addingTimeInterval(token.sendAfter.timeIntervalSince(timing.now()))
                addSending(sendingMessage(item, state: .queued(until: until)))
                batches[id]?.items.append(item)
                if let entry { sendingUndoEntries[item.id] = entry }
                start.queued.append(draft.id)
                track(watchBatchItem(id, item: item))
                if let entry = batches[id]?.undoEntry { environment.undo?.showToast(entry) }
            } catch {
                batches[id]?.failedAtStart.append(BatchSend.Failure(draft: draft,
                                                                    detail: (error as? MailPortError)?.description))
                start.failed.append(draft.id)
                if let entry = batches[id]?.undoEntry, case .checked = kind {
                    environment.undo?.retitle(entry, Self.batchTitle(kind, ordered,
                                                                     count: ordered.count - start.failed.count))
                }
            }
        }
        batches[id]?.queuing = false
        // An Undo or Quit that came while queuing goes on once this returns to the main actor, after the bookkeeping
        // below
        let notQueued = batches[id]?.notQueued ?? 0
        for waiter in batches[id]?.queueWaiters ?? [] { waiter.resume(returning: notQueued) }
        batches[id]?.queueWaiters = []
        guard let batch = batches[id] else { return start }
        guard !batch.items.isEmpty else {
            dropBatchUndo(batch)
            batches[id] = nil
            report(batch)
            return start
        }
        start.batch = id
        if let entry = batch.undoEntry, !batch.undone, batch.items.count != ordered.count {
            environment.undo?.retitle(entry, Self.batchTitle(kind, ordered, count: batch.items.count))
        }
        updateSendingLine()
        // Why: a slow queue may have outrun the window; once nothing is held the Undo goes, and a batch already out is
        // reported
        dropBatchUndoOncePast(id)
        settleBatch(id)
        // Why: every reminder intent is stored before the batch is reported started, so all survive a relaunch
        if batch.items.contains(where: { $0.reminder != nil }) { await sendReminderUpdate?.value }
        return start
    }

    /// How long every batch hold outlasts the Undo offered for it.
    static let batchHoldGrace: TimeInterval = 2

    private static func batchTitle(_ kind: BatchSend.Kind, _ drafts: [DraftSummary],
                                   count: Int) -> LocalizedStringResource {
        if case .scheduledNow = kind, let only = drafts.first {
            let fields = only.fields
            return "Sending to \(recipientSummary(fields.to + fields.cc + fields.bcc))…"
        }
        return count == 1 ? "Sending 1 draft…" : "Sending \(count) drafts…"
    }

    func sendScheduledNowAction(in thread: ThreadKey) -> ActionPerformance {
        guard canSend else {
            let title = environment.actions.descriptor(.sendScheduledNow)?.title ?? String(localized: "Send now")
            environment.actions.refuse(.sendScheduledNow, .unavailable(title))
            return .done
        }
        return .started(Task { [weak self] in _ = await self?.sendScheduledNow(in: thread) })
    }

    /// Sends the conversation's scheduled draft now instead of at its time, once the person confirms. It goes through
    /// the held-send window like any send, and Undo puts the schedule back. Nil when nothing was sent.
    @discardableResult
    public func sendScheduledNow(in thread: ThreadKey) async -> BatchSendStart? {
        guard canSend, let commands = environment.commands else { return nil }
        guard let row = await scheduledDraft(in: thread), let at = row.sendAt else {
            nothingScheduled()
            return nil
        }
        if refusesSendNow(row) { return nil }
        let condition = row.sendCondition
        let fields = row.fields
        let when = formatSendAt(at) + (condition == .ifNoReply ? Self.ifNoReplySuffix : "")
        let question = ScheduledSendNowQuestion(subject: fields.subject,
                                                recipients: Self.recipientSummary(fields.to + fields.cc + fields.bcc),
                                                scheduledFor: when)
        guard await environment.system.platform.confirmSendScheduledNow(question) else { return nil }
        // Why: the schedule may have changed or gone out while the question was up
        guard let current = await Self.first(environment.data.draft(row.id)) ?? nil, current.status == .scheduled,
              current.sendAt == at else {
            nothingScheduled()
            return nil
        }
        // A composer opened, or a Discard or Delete started, while the question was up
        if refusesSendNow(current) { return nil }
        // Why: a reminder chosen with the schedule goes with this send instead of being dropped with the schedule
        let reminder = await scheduledReminder(of: row.id)
        do {
            try await commands.cancelScheduledSend(row.id)
        } catch {
            let detail = (error as? MailPortError)?.description ?? String(localized: "Try again.")
            environment.notices.post(String(localized: "Couldn't send it now. \(detail)"), style: .error)
            return nil
        }
        forgetSending(draft: row.id)
        let unscheduled = await Self.first(environment.data.draft(row.id)) ?? nil
        let start = await startBatch([unscheduled ?? current], reminders: nil,
                                     kind: .scheduledNow(at: at, condition: condition), keeping: reminder)
        guard start.batch == nil else { return start }
        guard at.timeIntervalSince(timing.now()) >= Self.restoreLead else {
            environment.notices.post(String(localized: "Couldn't send it now. Its scheduled time has passed, so it's back in Drafts."),
                                     style: .error)
            return start
        }
        do {
            try await restoreSchedule(draft: row.id, at: at, condition: condition)
            if let reminder { restoreScheduledReminder(reminder, sendAt: at) }
            environment.notices.post(String(localized: "Couldn't send it now, so it stays scheduled for \(when)."),
                                     style: .error)
        } catch {
            environment.notices.post(String(localized: "Couldn't send it now. It's back in Drafts without its schedule."),
                                     style: .error)
        }
        return start
    }

    // Why: a composer opened, or a Discard or Delete started, while the confirmation was up. Sending those would
    // contradict what the person is doing with them there; they are left out and the notice says how many
    private func stillSendable(_ drafts: [DraftSummary]) -> [DraftSummary] {
        let open = Set(sessions.filter(\.isOpen).compactMap(\.draftKey))
        let discarding = draftKeysBeingDiscarded(among: drafts)
        let kept = drafts.filter { !open.contains($0.id) && !discarding.contains($0.id) }
        let left = drafts.count - kept.count
        if left > 0 {
            let text = left == 1
                ? String(localized: "1 draft wasn't sent: it's open in a composer or being discarded.")
                : String(localized: "\(left) drafts weren't sent: they're open in a composer or being discarded.")
            environment.notices.post(text, style: .info, duration: NoticeCenter.infoDuration)
        }
        return kept
    }

    // Why: Send now on a draft open in a composer, or one whose Discard or Delete is still in its undo window, would
    // contradict what the person is doing with it there
    private func refusesSendNow(_ row: DraftSummary) -> Bool {
        let open = Set(sessions.filter(\.isOpen).compactMap(\.draftKey))
        guard let reason = BatchSendPlan.contentReason(row, openInComposer: open,
                                                       beingDiscarded: draftKeysBeingDiscarded(among: [row])) else {
            return false
        }
        let text = BatchSendModel.text(for: reason) { [weak self] in self?.formatSendAt($0) ?? $0.formatted() }
        environment.notices.post(String(localized: "Not sent: \(text)."), style: .info, duration: NoticeCenter.infoDuration)
        return true
    }

    /// Drafts whose Discard (in a composer or in Drafts) or Delete is still in its undo window, among `drafts` and
    /// those this manager holds for it.
    func draftKeysBeingDiscarded(among drafts: [DraftSummary]) -> Set<DraftKey> {
        var keys = Set(pendingDiscards.values.compactMap(\.session.draftKey))
        keys.formUnion(pendingDraftDiscards.values)
        for pending in pendingThreadDiscards.values {
            keys.formUnion(pending.holds)
            keys.formUnion(pending.sessions.compactMap(\.draftKey))
            for draft in drafts {
                guard let filed = draft.thread,
                      pending.threads.contains(where: { Self.sameConversation(filed, $0) }) else { continue }
                keys.insert(draft.id)
            }
        }
        return keys
    }

    static func byAccount(_ drafts: [DraftSummary]) -> [DraftSummary] {
        var order: [AccountID] = []
        for draft in drafts where !order.contains(draft.account) { order.append(draft.account) }
        return order.flatMap { account in drafts.filter { $0.account == account } }
    }

    private func sendingMessage(_ item: BatchSend.Item, state: SendingMessage.State) -> SendingMessage {
        let fields = item.draft.fields
        let account = environment.router.accounts.first { $0.id == item.draft.account }?.account
        let from = fields.from ?? EmailAddress(name: account?.displayName, email: account?.email ?? "")
        return SendingMessage(id: item.id, draft: item.draft.id, account: item.draft.account, thread: item.draft.thread,
                              mode: item.draft.mode, from: from, to: fields.to, cc: fields.cc, bcc: fields.bcc,
                              subject: fields.subject, text: BatchSendPlan.plainText(fields),
                              attachmentNames: fields.attachments.map(\.filename), date: timing.now(), state: state)
    }

    private func rememberBatchReminder(_ draft: DraftSummary, rule: SentMailReminderRule) -> PendingSendReminder? {
        guard rule.scope == .externalRecipients,
              let account = environment.router.accounts.first(where: { $0.id == draft.account })?.account else { return nil }
        let fields = draft.fields
        guard let due = rule.dueDate(sentAt: timing.now(), recipients: (fields.to + fields.cc + fields.bcc).map(\.email),
                                     myAddresses: account.myAddresses, calendar: calendar) else { return nil }
        let intent = PendingSendReminder(draft: draft.id, thread: draft.thread, dueAt: due, kind: .ifNoReply)
        sendReminderDrafts.insert(draft.id)
        updatePendingSendReminders { list in list.filter { $0.draft != draft.id } + [intent] }
        return intent
    }

    private func watchBatchItem(_ batch: UUID, item: BatchSend.Item) -> Task<Void, Never> {
        let timing = self.timing
        let token = item.token
        return Task { [weak self] in
            let wait = token.sendAfter.timeIntervalSince(timing.now())
            if wait > 0 { try? await timing.sleepUntilSend(.milliseconds(Int(wait * 1000))) }
            // Why: quitting sends held items at once and marks them sending; they are still followed to the end
            guard let self, let state = self.batchItem(batch, item.id)?.state, state == .held || state == .sending
            else { return }
            self.setBatchItem(batch, item.id, .sending)
            self.setSending(item.id, .sending)
            self.dropBatchUndoOncePast(batch)
            await self.followBatchItem(batch, item: item)
        }
    }

    private func followBatchItem(_ batch: UUID, item: BatchSend.Item) async {
        do {
            for try await row in environment.data.draft(item.draft.id) {
                guard batchItem(batch, item.id)?.state == .sending else { return }
                switch row?.status {
                case nil, .sent?:
                    await batchItemSent(batch, item: item)
                    return
                case .sending?:
                    continue
                case .failed?, .editing?:
                    // Why: Undo cancelling this send puts the draft back to editing; Undo decides what happened to it
                    if batches[batch]?.cancelling.contains(item.id) == true {
                        batches[batch]?.unfollowed.insert(item.id)
                        return
                    }
                    finishBatchItem(batch, item, .failed(row?.lastError))
                    return
                case .scheduled?, .discarded?:
                    finishBatchItem(batch, item, .gone)
                    return
                }
            }
        } catch {}
    }

    private func batchItemSent(_ batch: UUID, item: BatchSend.Item) async {
        let rule = batches[batch]?.reminders
        let kind = batches[batch]?.kind
        finishBatchItem(batch, item, .sent)
        // A reminder chosen with a schedule that was sent now instead
        if rule == nil, let intent = item.reminder {
            await applySendReminder(intent)
            return
        }
        guard let rule else {
            if kind == .checked { await noteNoReminderWanted(item) }
            return
        }
        if let intent = item.reminder {
            await applySendReminder(intent)
        } else if rule.scope == .needsFollowUp,
                  let account = environment.router.accounts.first(where: { $0.id == item.draft.account })?.account {
            let fields = item.draft.fields
            let followUps = environment.followUps
            followUps.calendar = calendar
            await followUps.sendCommitted(draft: item.draft.id, account: account,
                                          recipients: (fields.to + fields.cc + fields.bcc).map(\.email),
                                          subject: fields.subject, text: BatchSendPlan.plainText(fields),
                                          thread: item.draft.thread, rule: rule, sentAt: timing.now())
        }
    }

    private func noteNoReminderWanted(_ item: BatchSend.Item) async {
        var conversation = item.draft.thread
        if conversation == nil { conversation = try? await environment.data.sentConversation(item.draft.id) }
        guard let thread = conversation else { return }
        await environment.followUps.noteNoReminderWanted(thread, sentAt: timing.now())
    }

    private func finishBatchItem(_ batch: UUID, _ item: BatchSend.Item, _ state: BatchSend.State) {
        setBatchItem(batch, item.id, state)
        switch state {
        case .sent:
            recovery.remove(item.draft.id)
            setSending(item.id, .sent)
        case .failed:
            forgetSendReminder(item.draft.id)
            setSending(item.id, .failed)
        case .gone, .cancelled:
            forgetSendReminder(item.draft.id)
            removeSending(item.id)
        case .held, .sending:
            break
        }
        settleBatch(batch)
    }

    private func batchItem(_ batch: UUID, _ id: UUID) -> BatchSend.Item? {
        batches[batch]?.items.first { $0.id == id }
    }

    private func setBatchItem(_ batch: UUID, _ id: UUID, _ state: BatchSend.State) {
        guard let index = batches[batch]?.items.firstIndex(where: { $0.id == id }) else { return }
        batches[batch]?.items[index].state = state
    }

    private func settleBatch(_ id: UUID) {
        guard let batch = batches[id], batch.isSettled else { return }
        dropBatchUndo(batch)
        batches[id] = nil
        report(batch)
    }

    /// Once the window has passed, or no draft in the batch can be held back any more, its Undo toast goes, even if
    /// the pointer is keeping it: its Undo would do nothing.
    private func dropBatchUndoOncePast(_ id: UUID) {
        guard let batch = batches[id], batch.undoEntry != nil else { return }
        let expired = batch.undoEnds.map { timing.now() >= $0 } ?? false
        let nothingHeld = !batch.queuing && !batch.items.contains(where: { $0.state == .held })
        guard expired || nothingHeld else { return }
        dropBatchUndo(batch)
        batches[id]?.undoEntry = nil
    }

    private func dropBatchUndo(_ batch: BatchSend) {
        guard let entry = batch.undoEntry else { return }
        environment.undo?.discard(entry)
    }

    private func report(_ batch: BatchSend) {
        // Why: a send-now that never started is reported by sendScheduledNow once the schedule is back
        if case .scheduledNow = batch.kind, batch.items.isEmpty { return }
        let sent = batch.sentCount
        let failures = batch.failures
        guard !failures.isEmpty else {
            guard sent > 0 else { return }
            let text: String
            if case .scheduledNow = batch.kind {
                text = String(localized: "Sent.")
            } else {
                text = sent == 1 ? String(localized: "Sent 1 draft.") : String(localized: "Sent \(sent) drafts.")
            }
            environment.notices.post(text, style: .info, duration: environment.notices.timing.brief)
            return
        }
        let failed = failures.count
        let total = sent + failed
        let message: String
        if sent > 0 {
            if failed == 1, let name = Self.noticeName(failures[0].draft) {
                message = String(localized: "\(sent) of \(total) sent. “\(name)” is still in Drafts.")
            } else {
                message = failed == 1 ? String(localized: "\(sent) of \(total) sent. 1 is still in Drafts.")
                                      : String(localized: "\(sent) of \(total) sent. \(failed) are still in Drafts.")
            }
        } else if failed == 1 {
            let detail = failures[0].detail.map { " " + $0 } ?? ""
            message = String(localized: "Couldn't send the draft.\(detail) It stays in Drafts.")
        } else {
            message = String(localized: "Couldn't send \(failed) drafts. They stay in Drafts.")
        }
        let keys = failures.map(\.draft.id)
        let reminders = batch.reminders
        let kind = batch.kind
        let account = failures[0].draft.account
        let show = NoticeCenter.Choice(String(localized: "Show Drafts")) { [weak self] in self?.showDrafts(account) }
        lastBatchFailures = keys
        environment.notices.post(message, style: .error, actionTitle: String(localized: "Retry"), duration: nil,
                                 secondary: show) { [weak self] in
            await self?.retryBatch(keys, reminders: reminders, kind: kind)
        }
    }

    /// The longest subject the one-line result notice can name next to its Retry and Show Drafts buttons.
    static let noticeNameLimit = 24

    /// A failed draft's subject for the result notice, or nil when it is empty or too long to fit.
    static func noticeName(_ draft: DraftSummary) -> String? {
        let subject = draft.fields.subject.trimmingCharacters(in: .whitespacesAndNewlines)
        return subject.isEmpty || subject.count > noticeNameLimit ? nil : subject
    }

    private func showDrafts(_ account: AccountID) {
        let router = environment.router
        if router.activeAccountID != account { router.switchAccount(to: account) }
        router.go(to: .system(.drafts))
    }

    /// Sends the drafts that failed again, after checking them as the confirmation did. Drafts that can't go now are
    /// reported and left alone.
    public func retryBatch(_ keys: [DraftKey], reminders: SentMailReminderRule?) async {
        await retryBatch(keys, reminders: reminders, kind: .checked)
    }

    func retryBatch(_ keys: [DraftKey], reminders: SentMailReminderRule?, kind: BatchSend.Kind) async {
        var rows: [DraftSummary] = []
        let failed = Set(keys)
        for key in keys {
            guard let row = await Self.first(environment.data.draft(key)) ?? nil else { continue }
            rows.append(row)
        }
        let open = Set(sessions.filter(\.isOpen).compactMap(\.draftKey))
        let discarding = draftKeysBeingDiscarded(among: rows)
        let ready = rows.filter {
            failed.contains($0.id) && BatchSendPlan.skipReason($0, openInComposer: open, beingDiscarded: discarding) == nil
        }
        let left = keys.count - ready.count
        if left > 0 {
            let text = left == 1 ? String(localized: "1 draft can't be sent as it is. Open it in Drafts to fix it.")
                                 : String(localized: "\(left) drafts can't be sent as they are. Open them in Drafts to fix them.")
            environment.notices.post(text, style: .info, duration: NoticeCenter.infoDuration)
        }
        guard !ready.isEmpty else { return }
        for key in ready.map(\.id) { forgetSending(draft: key) }
        await startBatch(ready, reminders: reminders, kind: kind)
    }

    func undoBatch(_ id: UUID) async throws {
        guard let commands = environment.commands, let kind = batches[id]?.kind else { return }
        // Why: Undo while drafts are still being queued stops the rest from being queued. Drafts already queued are
        // cancelled at once, before their holds can end while the draft in flight is still being queued; that one,
        // and any queued meanwhile, are cancelled once queuing stops. The batch is not reported until Undo is done
        batches[id]?.undone = true
        batches[id]?.undoing = true
        var cancelled: [BatchSend.Item] = []
        var late = 0
        var tried: Set<UUID> = []
        var failure: (any Error)?
        func cancelQueued() async {
            for item in batches[id]?.items ?? [] where !tried.contains(item.id) {
                tried.insert(item.id)
                // Why: a draft marked sending only means its hold ended; the store still cancels it until the send
                // queue has taken it, and refuses once it has
                guard let state = batchItem(id, item.id)?.state, state == .held || state == .sending else { continue }
                batches[id]?.cancelling.insert(item.id)
                var undone = false
                do {
                    undone = try await commands.cancelSend(item.token)
                    if !undone { late += 1 }
                } catch {
                    failure = error
                }
                batches[id]?.cancelling.remove(item.id)
                let unfollowed = batches[id]?.unfollowed.remove(item.id) != nil
                if undone {
                    cancelled.append(item)
                    finishBatchItem(id, item, .cancelled)
                } else if unfollowed {
                    track(Task { [weak self] in await self?.followBatchItem(id, item: item) })
                }
            }
        }
        await cancelQueued()
        var notQueued: Int?
        if batches[id]?.queuing == true {
            notQueued = await withCheckedContinuation { batches[id]?.queueWaiters.append($0) }
        }
        // Why: a draft can be queued while the first pass is cancelling, after which queuing stops on its own; it is
        // in neither pass's list unless this runs again whatever the state of queuing
        await cancelQueued()
        let back = cancelled.count + (notQueued ?? batches[id]?.notQueued ?? 0)
        let stillHeld = batches[id]?.items.contains(where: { $0.state == .held }) == true
        batches[id]?.undoing = false
        settleBatch(id)
        if let failure, stillHeld { throw failure }
        if case .scheduledNow(let at, let condition) = kind, let first = cancelled.first {
            await putScheduleBack(first.draft.id, at: at, condition: condition, reminder: first.reminder)
            return
        }
        let text: String
        if late > 0, back > 0 {
            text = String(localized: "\(back) back in Drafts. Too late for \(late).")
        } else if late > 0 {
            text = late == 1 ? String(localized: "Too late to undo 1 draft: it's already on its way.")
                             : String(localized: "Too late to undo \(late) drafts: they're already on their way.")
        } else if back > 0 {
            text = back == 1 ? String(localized: "Not sent. The draft is back in Drafts.")
                             : String(localized: "Not sent. The \(back) drafts are back in Drafts.")
        } else {
            return
        }
        environment.notices.post(text, style: .info, duration: NoticeCenter.infoDuration)
    }

    private func putScheduleBack(_ draft: DraftKey, at date: Date, condition: SendLaterCondition,
                                 reminder: PendingSendReminder?) async {
        guard date.timeIntervalSince(timing.now()) >= Self.restoreLead else {
            environment.notices.post(String(localized: "Not sent. Its scheduled time has passed, so it's back in Drafts."),
                                     style: .info, duration: NoticeCenter.infoDuration)
            return
        }
        do {
            try await restoreSchedule(draft: draft, at: date, condition: condition)
        } catch {
            let detail = (error as? MailPortError)?.description ?? String(localized: "Try again.")
            environment.notices.post(String(localized: "Not sent, and the schedule couldn't be put back. \(detail) It's in Drafts."),
                                     style: .error)
            return
        }
        if let reminder { restoreScheduledReminder(reminder, sendAt: date) }
        let when = formatSendAt(date) + (condition == .ifNoReply ? Self.ifNoReplySuffix : "")
        environment.notices.post(String(localized: "Not sent. It's scheduled for \(when) again."), style: .info,
                                 duration: NoticeCenter.infoDuration)
    }

    var heldBatchSendCount: Int {
        batches.values.reduce(0) { total, batch in total + batch.items.count { $0.state == .held } }
    }

    var isQueuingBatch: Bool { batches.values.contains(where: \.queuing) }

    /// On quit: stops every batch still being queued, so the drafts not queued yet stay in Drafts, then sends at once
    /// every draft already queued, the one in flight included, as quitting does with any held send.
    func releaseHeldBatches() async {
        let commands = environment.commands
        for id in Array(batches.keys) where batches[id]?.queuing == true {
            batches[id]?.stopped = true
            _ = await withCheckedContinuation { batches[id]?.queueWaiters.append($0) }
        }
        for (id, batch) in batches {
            for item in batch.items where batchItem(id, item.id)?.state == .held {
                setBatchItem(id, item.id, .sending)
                _ = try? await commands?.sendNow(item.token)
            }
        }
    }
}
