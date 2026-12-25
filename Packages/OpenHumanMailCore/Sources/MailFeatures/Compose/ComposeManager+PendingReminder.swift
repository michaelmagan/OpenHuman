import Foundation
import MailModel
import OpenHumanCore

public struct PendingSendReminder: Codable, Sendable, Hashable {
    public var draft: DraftKey
    public var thread: ThreadKey?
    public var dueAt: Date
    public var kind: ReminderKind
    /// Set when the intent waits for a scheduled send: the reminder starts only once that send goes out, never before
    /// this time. Nil for a send that is already on its way.
    public var sendAt: Date?

    public init(draft: DraftKey, thread: ThreadKey?, dueAt: Date, kind: ReminderKind, sendAt: Date? = nil) {
        self.draft = draft
        self.thread = thread
        self.dueAt = dueAt
        self.kind = kind
        self.sendAt = sendAt
    }
}

extension ComposeSettings {
    public static let pendingSendReminders = AppSettingKey<[PendingSendReminder]>(name: "compose.pending_send_reminders",
                                                                                  defaultValue: [])
}

extension ComposeManager {
    /// Stores the "remind me" intent for a send that is now held, so it survives a relaunch. Returns the write, which
    /// the caller awaits before reporting the send started; nil when the send gets no reminder.
    @discardableResult
    func rememberSendReminder(of session: ComposeSession, draft key: DraftKey) async -> Task<Void, Never>? {
        let due: (Date, ReminderKind)?
        if let chosen = session.pendingReminder {
            due = (chosen.dueAt, chosen.kind)
        } else {
            let rule = await SentMailReminderRule.load(from: environment.settings)
            if rule.scope == .externalRecipients,
               let date = rule.dueDate(sentAt: timing.now(), recipients: session.allRecipients.map(\.email),
                                       myAddresses: session.account.myAddresses, calendar: calendar) {
                due = (date, .ifNoReply)
            } else {
                due = nil
            }
        }
        guard let (dueAt, kind) = due else { return nil }
        let intent = PendingSendReminder(draft: key, thread: session.thread ?? session.draftThread, dueAt: dueAt, kind: kind)
        sendReminderDrafts.insert(key)
        return updatePendingSendReminders { list in list.filter { $0.draft != key } + [intent] }
    }

    func forgetSendReminder(_ draft: DraftKey) {
        sendReminderDrafts.remove(draft)
        updatePendingSendReminders { list in list.filter { $0.draft != draft } }
    }

    // A draft deleted here was never sent: the reminder waiting for its send goes with it. Checked against the store,
    // since a discard can land on a draft the scheduler has already sent
    func forgetSendReminderIfDiscarded(_ draft: DraftKey) async {
        if await wasDiscarded(draft) { forgetSendReminder(draft) }
    }

    func resumePendingSendReminders() {
        guard canSend else { return }
        updatePendingSendReminders { [weak self] list in
            guard let self else { return list }
            for intent in list where !self.sendReminderDrafts.contains(intent.draft) {
                let follower = self.follow(intent)
                // Why: a scheduled send can be days away, so settling must not wait for its follower
                if intent.sendAt == nil { self.track(follower) }
            }
            return list
        }
    }

    /// Keeps a "remind me" chosen before scheduling until the scheduled send goes out, so the reminder starts at the send
    /// and is anchored on the sent message. Cancelling the schedule drops it.
    func setPendingReminderOnSchedule(_ session: ComposeSession) {
        guard let reminder = session.pendingReminder else { return }
        session.pendingReminder = nil
        guard let key = session.draftKey, environment.actions.threadActions != nil else {
            environment.notices.post(String(localized: "Scheduled. Set its reminder once it has gone out: find it in Sent and press ⇧H."),
                                     style: .info, duration: NoticeCenter.infoDuration)
            return
        }
        let sendAt = scheduledTime(of: key) ?? session.sendAt ?? timing.now()
        let intent = PendingSendReminder(draft: key, thread: session.thread ?? session.draftThread, dueAt: reminder.dueAt,
                                         kind: reminder.kind, sendAt: sendAt)
        sendReminderDrafts.insert(key)
        updatePendingSendReminders { list in list.filter { $0.draft != key } + [intent] }
        _ = follow(intent)
    }

    /// A reminder chosen when the draft was scheduled waits in the stored intents for that send. Sending the draft now
    /// replaces its schedule, so the reminder comes back to the composer: it goes with this send, and an Undo leaves it
    /// chosen on the plain draft instead of dropping it.
    func adoptScheduledReminder(of session: ComposeSession, draft key: DraftKey) async {
        guard session.pendingReminder == nil, let intent = await scheduledReminder(of: key),
              session.pendingReminder == nil else { return }
        session.pendingReminder = ComposeSession.PendingReminder(dueAt: intent.dueAt, kind: intent.kind)
    }

    /// The reminder chosen with the draft's schedule, waiting in the stored intents for that send.
    func scheduledReminder(of key: DraftKey) async -> PendingSendReminder? {
        guard let settings = environment.settings else { return nil }
        await sendReminderUpdate?.value
        let list = (try? await settings.get(ComposeSettings.pendingSendReminders)) ?? []
        return list.last { $0.draft == key && $0.sendAt != nil }
    }

    /// Keeps a reminder chosen with a schedule waiting for that schedule again, once it is back at `sendAt`.
    func restoreScheduledReminder(_ reminder: PendingSendReminder, sendAt: Date) {
        let intent = PendingSendReminder(draft: reminder.draft, thread: reminder.thread, dueAt: reminder.dueAt,
                                         kind: reminder.kind, sendAt: sendAt)
        sendReminderDrafts.insert(intent.draft)
        updatePendingSendReminders { list in list.filter { $0.draft != intent.draft } + [intent] }
        _ = follow(intent)
    }

    /// Stores a reminder chosen with a schedule for a send of that draft now instead, which starts it once sent.
    func rememberReminderForSendNow(_ reminder: PendingSendReminder) -> PendingSendReminder {
        let intent = PendingSendReminder(draft: reminder.draft, thread: reminder.thread, dueAt: reminder.dueAt,
                                         kind: reminder.kind)
        sendReminderDrafts.insert(intent.draft)
        updatePendingSendReminders { list in list.filter { $0.draft != intent.draft } + [intent] }
        return intent
    }

    private func scheduledTime(of key: DraftKey) -> Date? {
        for message in sending.reversed() where message.draft == key {
            if case .scheduled(let at) = message.state { return at }
        }
        return nil
    }

    private func follow(_ intent: PendingSendReminder) -> Task<Void, Never> {
        let stream = environment.data.draft(intent.draft)
        let waitsForSchedule = intent.sendAt != nil
        return Task { [weak self] in
            defer { self?.endedSendReminderFollowers += 1 }
            var sendAt = intent.sendAt
            do {
                for try await row in stream {
                    guard let self else { return }
                    switch row?.status {
                    case nil, .sent?:
                        // Why: a draft deleted here also leaves the stream; it was never sent, so it gets no reminder
                        if row == nil, await self.wasDiscarded(intent.draft) {
                            self.forgetSendReminder(intent.draft)
                            return
                        }
                        if waitsForSchedule {
                            // Why: a later schedule of the same draft replaces this intent and follows it itself
                            guard await self.isPending(intent) else { return }
                            var sent = intent
                            sent.sendAt = sendAt
                            await self.applySendReminder(sent)
                        } else {
                            await self.applySendReminder(intent)
                        }
                        return
                    case .sending?:
                        continue
                    case .scheduled? where waitsForSchedule:
                        if let at = row?.sendAt { sendAt = at }
                        continue
                    case .editing?, .failed?, .scheduled?, .discarded?:
                        if waitsForSchedule {
                            // Why: only this schedule's intent goes; one stored meanwhile for a send now stays
                            guard await self.isPending(intent) else { return }
                            self.updatePendingSendReminders { list in list.filter { $0 != intent } }
                            return
                        }
                        self.forgetSendReminder(intent.draft)
                        return
                    }
                }
            } catch {}
        }
    }

    func applySendReminder(_ intent: PendingSendReminder) async {
        forgetSendReminder(intent.draft)
        var conversation = intent.thread
        if conversation == nil { conversation = try? await environment.data.sentConversation(intent.draft) }
        guard let thread = conversation, let actions = environment.actions.threadActions else {
            environment.notices.post(String(localized: "Sent. The reminder wasn't set: find the message in Sent and press ⇧H."),
                                     style: .error)
            return
        }
        let earliest = max(timing.now(), intent.sendAt ?? .distantPast).addingTimeInterval(60)
        await actions.remind(thread, at: max(intent.dueAt, earliest), kind: intent.kind, host: environment.router,
                             advancing: false)?.value
    }

    // Why: a draft that left Gmail elsewhere is stored as discarded even when another device or Gmail sent it, so
    // only a delete made here counts. Unknown counts as sent, so a store that can't tell keeps the reminder
    func wasDiscarded(_ draft: DraftKey) async -> Bool {
        guard discardedHere.contains(draft) else { return false }
        let outcome = try? await environment.data.draftOutcome(draft)
        return outcome == .discarded
    }

    private func isPending(_ intent: PendingSendReminder) async -> Bool {
        await sendReminderUpdate?.value
        guard let settings = environment.settings else { return true }
        let list = (try? await settings.get(ComposeSettings.pendingSendReminders)) ?? []
        return list.contains(intent)
    }

    @discardableResult
    func updatePendingSendReminders(
        _ change: @escaping @MainActor ([PendingSendReminder]) -> [PendingSendReminder]
    ) -> Task<Void, Never> {
        let previous = sendReminderUpdate
        let settings = environment.settings
        let task = Task { @MainActor in
            await previous?.value
            guard let settings else { return }
            let list = (try? await settings.get(ComposeSettings.pendingSendReminders)) ?? []
            let next = change(list)
            if next != list { try? await settings.set(ComposeSettings.pendingSendReminders, next) }
        }
        sendReminderUpdate = task
        track(task)
        return task
    }
}
