import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanStore
import Synchronization

/// Runs "Remind me" (snoozes and reminders are one feature): returns threads when their reminder is due, ends
/// "only if no one replies" reminders on a reply, keeps auto-replies from ending a reminder, and moves reminders
/// kept only on this Mac into Gmail labels.
struct SnoozeRunner: ScheduleRunner {
    let context: RunnerContext
    private let log = Log(.scheduler)
    private let automated = AutomatedCache()

    static let tidyLimit = 50

    init(_ context: RunnerContext) { self.context = context }

    var kind: ScheduleKind { .snooze }

    /// How often live reminders are looked at between due times, so a reply or an auto-reply is handled soon after
    /// it syncs. Passes that find nothing to change locally make no Gmail calls.
    static let replyCheckInterval: TimeInterval = 300

    func nextDue(account: AccountID, now: Date) async throws -> Date? {
        let due = try context.store.nextDueTime(account: account, kinds: [.snooze])
            .map { $0.addingTimeInterval(context.jitter.timeInterval) }
        let rows = try context.store.activeReminderRows(account: account)
        let migrated = try context.store.isReminderMigrationDone(account: account)
        guard !rows.isEmpty || !migrated else { return due }
        let check = now.addingTimeInterval(Self.replyCheckInterval)
        return due.map { min($0, check) } ?? check
    }

    func reconcile(account: AccountID, now: Date) async throws {
        let store = context.store
        let cutoff = now.addingTimeInterval(-context.jitter.timeInterval)
        let rows = try store.activeReminderRows(account: account)
        var queued = false

        guard context.isReachable() else {
            queued = try fireOffline(rows, account: account, cutoff: cutoff, now: now)
            if queued { await context.pokeDrainer() }
            return
        }

        let nameByID = try ScheduleGuard.labelNamesByID(context)
        var pending: [(ReminderCacheRow, ScheduleLabel)] = []
        for row in rows {
            guard case let .schedule(stamp) = ScheduleLabel.parse(row.labelName), stamp.isReminder else { continue }
            let due = !stamp.isSomeday && stamp.due <= cutoff
            if row.hasPendingOps && !due { continue }
            let local = try localMessages(row.ref, nameByID: nameByID)
            let action = RemindDecision.decide(stamp: stamp, messages: local, now: cutoff)
            if action == .nothing { continue }
            // Why: a person's reply already brought the thread back; once every newer message has been checked
            // there is nothing to do until the due time, so later passes make no Gmail calls
            if action == .returnedEarly, allChecked(local, stamp: stamp) { continue }
            pending.append((row, stamp))
        }
        let migrate = !(try store.isReminderMigrationDone(account: account))

        if !pending.isEmpty || migrate {
            let guardian = ScheduleGuard(context)
            guard await guardian.historyCheck() else { return }
            if migrate {
                let report = try store.migrateLocalReminders(account: account)
                if report.queued > 0 {
                    queued = true
                    log.notice("account \(account.rawValue): moved \(report.queued) local reminders to Gmail labels")
                }
            }
            var stopped = false
            for (row, stamp) in pending {
                let check = try await guardian.confirmReminder(row.ref, expected: row.labelName)
                guard case let .confirmed(live) = check else { stopped = true; continue }
                let messages = try await classify(live, ref: row.ref, stamp: stamp)
                let action = RemindDecision.decide(stamp: stamp, messages: messages, now: cutoff)
                if try apply(action, row: row, stamp: stamp, now: now) { queued = true }
            }
            if stopped { _ = await guardian.historyCheck() }
        }

        if try store.tidyReturnedLabels(account: account, limit: Self.tidyLimit) > 0 { queued = true }
        if queued { await context.pokeDrainer() }
    }

    /// Offline at the due time: return the thread anyway, on time. The drainer checks Gmail's labels before the
    /// change goes out, so a reminder that was changed or ended elsewhere meanwhile is left alone.
    private func fireOffline(_ rows: [ReminderCacheRow], account: AccountID, cutoff: Date, now: Date) throws -> Bool {
        var queued = false
        let nameByID = try ScheduleGuard.labelNamesByID(context)
        for row in rows {
            guard case let .schedule(stamp) = ScheduleLabel.parse(row.labelName), stamp.isReminder,
                  !stamp.isSomeday, stamp.due <= cutoff, !row.hasPendingOps else { continue }
            let local = try localMessages(row.ref, nameByID: nameByID)
            // Why: a reply that already synced ends an "only if no one replies" reminder instead; that and every
            // other change waits until Gmail can be asked
            guard case let .fire(remove, ids) = RemindDecision.decide(stamp: stamp, messages: local, now: cutoff) else {
                continue
            }
            let receipt = try context.store.fireReminderLabels(row.ref, removeNames: remove,
                                                               messageIDs: ids.map { GmailMessageID($0) }, now: now)
            guard !receipt.operationIDs.isEmpty else { continue }
            queued = true
            log.info("account \(account.rawValue): reminder returned thread \(row.ref.rowID.rawValue) while offline")
            context.emit(Self.returned(row.ref, stamp: stamp, now: now))
        }
        return queued
    }

    private func localMessages(_ ref: ThreadRef, nameByID: [String: String]) throws -> [RemindDecision.Message] {
        try context.store.reminderMessageFacts(ref).map { f in
            let id = f.gmailID.rawValue
            return RemindDecision.Message(id: id, internalDate: f.internalDate, mid: f.mid, labels: Self.labels(of: f, nameByID),
                                          isFromMe: f.isFromMe,
                                          automated: ReplyClassifier.isAutomated(sender: f.fromEmail) || f.hasCalendarInvite
                                              || automated.value(id) == true)
        }
    }

    /// Label names, with the draft, trash and spam state this device knows even before Gmail's labels say so.
    static func labels(of f: ReminderMessageFacts, _ nameByID: [String: String]) -> Set<String> {
        var labels = Set(f.labelIDs.map { nameByID[$0] ?? $0 })
        if f.isDraft { labels.insert("DRAFT") }
        if f.inTrash { labels.insert("TRASH") }
        if f.inSpam { labels.insert("SPAM") }
        return labels
    }

    /// Whether every newer message that could be a reply already has a verdict from its headers.
    private func allChecked(_ messages: [RemindDecision.Message], stamp: ScheduleLabel) -> Bool {
        guard let anchor = RemindDecision.anchor(for: stamp.name, in: messages) else { return true }
        return messages.allSatisfy { m in
            !m.isVisible || m.isMine || m.automated || !RemindDecision.isNewer(m, than: anchor)
                || automated.value(m.id) != nil
        }
    }

    /// Live messages with what this device knows about them. Only messages newer than the anchor that are not the
    /// user's own are checked for automated headers; a failed check counts the message as a reply. A message this
    /// device has not synced yet is the user's own when Gmail files it as sent or its sender is one of the account's
    /// addresses.
    private func classify(_ live: [ScheduleGuard.LiveMessage], ref: ThreadRef,
                          stamp: ScheduleLabel) async throws -> [RemindDecision.Message] {
        let known = try context.store.reminderMessageFacts(ref)
        let facts = Dictionary(known.map { ($0.gmailID.rawValue, $0) }, uniquingKeysWith: { first, _ in first })
        var messages = live.map { m in
            RemindDecision.Message(id: m.id, internalDate: m.internalDate, mid: facts[m.id]?.mid, labels: m.labels,
                                   isFromMe: facts[m.id]?.isFromMe)
        }
        guard let anchor = RemindDecision.anchor(for: stamp.name, in: messages) else { return messages }
        var mine: Set<String>?
        for i in messages.indices {
            let m = messages[i]
            guard m.isVisible, !m.isMine, RemindDecision.isNewer(m, than: anchor) else { continue }
            if facts[m.id]?.hasCalendarInvite == true {
                messages[i].automated = true
                continue
            }
            if let sender = facts[m.id]?.fromEmail, !sender.isEmpty, ReplyClassifier.isAutomated(sender: sender) {
                messages[i].automated = true
                continue
            }
            if let known = automated.value(m.id) {
                messages[i].automated = known
                continue
            }
            do {
                let head = try await context.api.getMessage(id: m.id, format: .metadata,
                                                            metadataHeaders: ReplyClassifier.headers, priority: .sync)
                if facts[m.id] == nil, let from = ReplyClassifier.header("From", in: head.payload?.headers ?? []),
                   let address = ReplyClassifier.address(in: from) {
                    if mine == nil { mine = try context.store.ownAddresses(account: ref.accountID) }
                    if mine?.contains(address) == true {
                        messages[i].isFromMe = true
                        continue
                    }
                }
                var verdict = ReplyClassifier.isAutomated(head)
                if !verdict, ReplyClassifier.mayHideCalendarPart(head) {
                    // Why: metadata has no MIME parts, and a calendar response hides its part inside a multipart body
                    let full = try await context.api.getMessage(id: m.id, format: .full, metadataHeaders: [],
                                                                priority: .sync)
                    verdict = ReplyClassifier.isAutomated(full)
                }
                automated.store(m.id, verdict)
                messages[i].automated = verdict
            } catch {
                log.notice("thread \(ref.rowID.rawValue): reply check failed (\(AccountSyncer.code(error))); counted as a reply")
            }
        }
        return messages
    }

    private func apply(_ action: RemindDecision.Action, row: ReminderCacheRow, stamp: ScheduleLabel,
                       now: Date) throws -> Bool {
        let store = context.store
        let ref = row.ref
        let thread = ref.rowID.rawValue
        func ids(_ list: [String]) -> [GmailMessageID] { list.map { GmailMessageID($0) } }
        switch action {
        case .nothing, .returnedEarly:
            return false
        case let .fire(remove, messageIDs):
            let receipt = try store.fireReminderLabels(ref, removeNames: remove, messageIDs: ids(messageIDs), now: now)
            guard !receipt.operationIDs.isEmpty else { return false }
            log.info("account \(ref.accountID.rawValue): reminder returned thread \(thread)")
            context.emit(Self.returned(ref, stamp: stamp, now: now))
            return true
        case let .cancel(remove, messageIDs):
            let receipt = try store.cancelReminderLabels(ref, removeNames: remove, messageIDs: ids(messageIDs),
                                                         addInbox: false)
            if !receipt.operationIDs.isEmpty { log.info("thread \(thread): reminder ended by a reply") }
            return !receipt.operationIDs.isEmpty
        case let .rehide(messageIDs):
            let receipt = try store.rehideReminderMessages(ref, messageIDs: ids(messageIDs))
            if !receipt.operationIDs.isEmpty {
                log.notice("thread \(thread): remind.rehide \(messageIDs.count) automated messages")
            }
            return !receipt.operationIDs.isEmpty
        case let .cancelledElsewhere(remove, messageIDs):
            let receipt = try store.cancelReminderLabels(ref, removeNames: remove, messageIDs: ids(messageIDs),
                                                         addInbox: false)
            if !receipt.operationIDs.isEmpty { log.info("thread \(thread): reminder ended outside OpenHuman") }
            return !receipt.operationIDs.isEmpty
        case let .normalize(keep, remove, messageIDs):
            let receipt = try store.normalizeSnooze(ref, keep: keep, remove: remove, messageIDs: ids(messageIDs))
            return !receipt.operationIDs.isEmpty
        }
    }

    /// The event for a returned thread. Reminder stamps are notified like reminders always were (pre-scheduled by the
    /// notification mirror, with a missed-reminder notice when late); older snooze stamps keep the "returned" notice.
    static func returned(_ ref: ThreadRef, stamp: ScheduleLabel, now: Date) -> EngineEvent {
        let late = Duration.elapsed(from: stamp.due, to: now)
        return stamp.kind == .reminder ? .reminderFired(ref, overdueBy: late) : .snoozeWoke(ref, overdueBy: late)
    }

    static func hasWork(_ due: DueItems) -> Bool {
        !due.snoozesToWake.isEmpty || !due.snoozesWokenByMail.isEmpty || !due.snoozesToNormalize.isEmpty
    }
}

/// Which messages were found automated, so a reminder that came back early is not re-checked on every pass.
final class AutomatedCache: Sendable {
    private let values = Mutex<[String: Bool]>([:])
    static let limit = 5_000

    func value(_ id: String) -> Bool? { values.withLock { $0[id] } }

    func store(_ id: String, _ verdict: Bool) {
        values.withLock {
            if $0.count >= Self.limit { $0.removeAll() }
            $0[id] = verdict
        }
    }
}
