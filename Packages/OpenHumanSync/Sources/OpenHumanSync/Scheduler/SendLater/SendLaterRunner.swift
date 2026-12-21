import Foundation
import OpenHumanCore
import OpenHumanStore
import Synchronization

struct SendLaterRunner: ScheduleRunner {
    let context: RunnerContext
    static let missedAfter: Duration = .seconds(24 * 3_600)
    static let attemptsPerDraft = 2
    // A past-due draft whose changes never got an upload is flagged after this long
    static let unqueuedUploadGrace: Duration = .seconds(300)
    // A due draft held this long past its time because a composer has it open is flagged instead of sent; closing the
    // composer later never sends a message that late with no warning and no undo
    static let heldOpenLimit: Duration = .seconds(30 * 60)
    static let heldOpenReason = "scheduled time passed while its draft was open"
    private let log = Log(.scheduler)
    private let isDraftBeingEdited: @Sendable (DraftID) -> Bool
    private let holds: EditingHolds

    init(_ context: RunnerContext, isDraftBeingEdited: @escaping @Sendable (DraftID) -> Bool = { _ in false }) {
        self.context = context
        self.isDraftBeingEdited = isDraftBeingEdited
        holds = Self.persistedHolds(context)
    }

    // Where each announced hold is kept, so `heldOpenLimit` still counts from the first notice after a relaunch or a
    // rebuilt runtime instead of starting again
    static let heldOpenKey = SettingKey<[String: EditingHolds.Announcement]>(
        name: "send_later.held_open", defaultValue: [:], isSafetyKey: false)

    // A hold whose send time is this far past is of no more use: `localVerdict` flags the draft as missed by then
    static func isCurrent(_ held: EditingHolds.Announcement, now: Date) -> Bool {
        now.timeIntervalSince(held.sendAt) < missedAfter.timeInterval + heldOpenLimit.timeInterval
    }

    private static func persistedHolds(_ context: RunnerContext) -> EditingHolds {
        let store = context.store
        let scope = SettingScope.account(context.account)
        let now = context.clock.now
        let stored = (try? store.setting(heldOpenKey, scope: scope)) ?? [:]
        var announced: [DraftID: EditingHolds.Announcement] = [:]
        for (id, held) in stored where isCurrent(held, now: now) { announced[DraftID(id)] = held }
        let log = Log(.scheduler)
        return EditingHolds(announced: announced) { id, held, now in
            do {
                var saved = try store.setting(Self.heldOpenKey, scope: scope).filter { Self.isCurrent($0.value, now: now) }
                saved[id.rawValue] = held
                try store.setSetting(Self.heldOpenKey, saved, scope: scope)
            } catch {
                log.notice("scheduled send \(id.rawValue): its held-open notice time was not stored")
            }
        }
    }

    var kind: ScheduleKind { .sendLater }

    func nextDue(account: AccountID, now: Date) async throws -> Date? {
        try context.store.nextDueTime(account: account, kinds: [.sendLater])
            .map { $0.addingTimeInterval(context.jitter.timeInterval) }
    }

    func reconcile(account: AccountID, now: Date) async throws {
        let store = context.store
        let cutoff = now.addingTimeInterval(-context.jitter.timeInterval)
        // Why: a conversation moved to Trash or Spam on another device or in Gmail must not get its scheduled reply.
        // Held drafts are no longer due; ones whose conversation was moved back are released, or flagged if their time
        // passed. A send already queued but not started is stopped too
        for id in try store.updateScheduledSendHolds(account: account, now: now) {
            log.notice("account \(account.rawValue): scheduled send \(id.rawValue) held: its conversation is in Trash or Spam")
            context.emit(.scheduledSendNeedsConfirmation(id))
        }
        for draft in try store.scheduledSendsStuckUploading(account: account, now: cutoff,
                                                             unqueuedAfter: Self.unqueuedUploadGrace)
        where !isDraftBeingEdited(draft.id) {
            try store.markScheduledSendNeedsAttention(draft.id, reason: MailStore.scheduledUploadFailedReason)
            log.notice("account \(account.rawValue): scheduled send \(draft.id.rawValue) needs attention (not uploaded)")
            context.emit(.scheduledSendNeedsConfirmation(draft.id))
        }
        var candidates: [DraftID] = []
        let due = try store.dueItems(account: account, now: cutoff).scheduledSendsDue
        holds.keep(only: Set(due.map(\.id)))
        for draft in due {
            let local = Self.localVerdict(draft, now: now)
            if let reason = local ?? heldOpenVerdict(draft, now: now) {
                holds.release(draft.id)
                holds.forget(draft.id, now: now)
                try store.markScheduledSendNeedsAttention(draft.id, reason: reason)
                log.notice("account \(account.rawValue): scheduled send \(draft.id.rawValue) needs attention (\(reason))")
                context.emit(local == nil ? .scheduledSendHeldOpenExpired(draft.id) : .scheduledSendNeedsConfirmation(draft.id))
            } else if heldForEditing(draft, now: now) {
                continue
            } else {
                candidates.append(draft.id)
            }
        }
        guard !candidates.isEmpty else { return }
        let guardian = ScheduleGuard(context)
        guard await guardian.historyCheck() else { return }

        var queued = false
        var dueByID: [DraftID: DraftListItem]?
        func currentDue(_ id: DraftID) throws -> DraftListItem? {
            if dueByID == nil {
                dueByID = Dictionary(
                    try store.dueItems(account: account, now: cutoff).scheduledSendsDue.map { ($0.id, $0) },
                    uniquingKeysWith: { first, _ in first })
            }
            return dueByID?[id]
        }
        for id in candidates {
            attempts: for _ in 0..<Self.attemptsPerDraft {
                guard let draft = try currentDue(id), Self.localVerdict(draft, now: now) == nil else { break }
                switch try await guardian.confirmScheduledSend(draft) {
                case .proceed:
                    break
                case .stop:
                    dueByID = nil
                    continue attempts
                case .needsAttention(let reason):
                    try store.markScheduledSendNeedsAttention(id, reason: reason)
                    log.notice("account \(account.rawValue): scheduled send \(id.rawValue) needs attention (\(reason))")
                    context.emit(.scheduledSendNeedsConfirmation(id))
                    break attempts
                }
                switch try store.scheduledSendHasReply(draft) {
                case false?:
                    break
                case true?:
                    try store.cancelScheduledSend(id)
                    log.notice("account \(account.rawValue): scheduled send \(id.rawValue) cancelled: a reply came first")
                    context.emit(.scheduledSendCancelledByReply(id))
                    break attempts
                case nil:
                    let reason = "unknown send condition"
                    try store.markScheduledSendNeedsAttention(id, reason: reason)
                    log.notice("account \(account.rawValue): scheduled send \(id.rawValue) needs attention (\(reason))")
                    context.emit(.scheduledSendNeedsConfirmation(id))
                    break attempts
                }
                guard !heldForEditing(draft, now: now), heldOpenVerdict(draft, now: now) == nil,
                      let sendAt = draft.sendAt else { break attempts }
                holds.release(id)
                holds.forget(id, now: now)
                do {
                    // The store re-reads the row: a reschedule, cancel or discard since `currentDue` wins
                    _ = try store.sendScheduled(id, dueAt: sendAt, now: now)
                } catch StoreError.conflict(let reason) {
                    log.notice("account \(account.rawValue): scheduled send \(id.rawValue) not sent: \(reason)")
                    dueByID = nil
                    break attempts
                }
                log.info("account \(account.rawValue): scheduled send \(id.rawValue) queued")
                queued = true
                break
            }
        }
        if queued { await context.pokeDrainer() }
    }

    // Sending while a composer has the draft open would send the last uploaded copy of a half-edited message, or one
    // the person opened to change or cancel. Wait until the composer closes. Every held pass reports the hold, so the
    // app can show its notice again after something removed it; `first` marks the pass that started it.
    // `heldOpenVerdict` flags one held past `heldOpenLimit`
    private func heldForEditing(_ draft: DraftListItem, now: Date) -> Bool {
        guard isDraftBeingEdited(draft.id) else {
            holds.release(draft.id)
            // Why: a hold that ended within its limit is over. A send that then fails for another reason, such as
            // being offline, must not be flagged later as held open
            if let sendAt = draft.sendAt, let heldAt = holds.announced(draft.id, sendAt: sendAt),
               now.timeIntervalSince(heldAt) < Self.heldOpenLimit.timeInterval {
                holds.forget(draft.id, now: now)
            }
            return false
        }
        _ = holds.note(draft.id, version: draft.localVersion, now: now)
        if let sendAt = draft.sendAt {
            let first = holds.announce(draft.id, sendAt: sendAt, now: now)
            if first {
                log.info("account \(context.account.rawValue): scheduled send \(draft.id.rawValue) held while open in a composer")
            }
            context.emit(.scheduledSendHeldOpen(draft.id, dueAt: sendAt, first: first))
        }
        return true
    }

    // Why: a draft held open past its time for longer than `heldOpenLimit` must not go out the moment its composer
    // closes, perhaps hours late with no undo. It needs the person to send or reschedule it. The limit counts from the
    // announced hold, so the person always had the notice first. A draft that was never held (Mail was closed or
    // asleep) is not affected; `localVerdict` handles a missed one
    private func heldOpenVerdict(_ draft: DraftListItem, now: Date) -> String? {
        guard let sendAt = draft.sendAt, let heldAt = holds.announced(draft.id, sendAt: sendAt),
              now.timeIntervalSince(heldAt) >= Self.heldOpenLimit.timeInterval else { return nil }
        return Self.heldOpenReason
    }

    static func localVerdict(_ draft: DraftListItem, now: Date) -> String? {
        guard draft.origin == .user || draft.reviewState == .approved else { return "needs review" }
        if let sendAt = draft.sendAt, now.timeIntervalSince(sendAt) >= missedAfter.timeInterval { return "missed" }
        return nil
    }
}

// Per draft: the stored version seen while it was open in a composer, and since when that version has been unchanged.
// Separately, the send time whose hold was announced: kept after the composer closes, so a draft held past its limit is
// still known as held open when it next comes up, and announced as new only once per send time. Forgotten when the
// hold ends within its limit
final class EditingHolds: Sendable {
    struct Announcement: Codable, Sendable, Equatable {
        var sendAt: Date
        var at: Date
    }

    private let entries = Mutex<[DraftID: (version: Int, since: Date)]>([:])
    private let announcements: Mutex<[DraftID: Announcement]>
    // Called outside the lock when an announcement starts (with it) or is forgotten (with nil)
    private let persist: @Sendable (DraftID, Announcement?, Date) -> Void

    init(announced: [DraftID: Announcement] = [:],
         persist: @escaping @Sendable (DraftID, Announcement?, Date) -> Void = { _, _, _ in }) {
        announcements = Mutex(announced)
        self.persist = persist
    }

    func announce(_ id: DraftID, sendAt: Date, now: Date) -> Bool {
        let first = announcements.withLock { held -> Bool in
            guard held[id]?.sendAt != sendAt else { return false }
            held[id] = Announcement(sendAt: sendAt, at: now)
            return true
        }
        if first { persist(id, Announcement(sendAt: sendAt, at: now), now) }
        return first
    }

    // When the hold of this send time was announced, if it was
    func announced(_ id: DraftID, sendAt: Date) -> Date? {
        announcements.withLock { held in held[id].flatMap { $0.sendAt == sendAt ? $0.at : nil } }
    }

    func forget(_ id: DraftID, now: Date) {
        let removed = announcements.withLock { $0.removeValue(forKey: id) }
        if removed != nil { persist(id, nil, now) }
    }

    func note(_ id: DraftID, version: Int, now: Date) -> Date {
        entries.withLock { held in
            if let entry = held[id], entry.version == version { return entry.since }
            held[id] = (version, now)
            return now
        }
    }

    func release(_ id: DraftID) { entries.withLock { _ = $0.removeValue(forKey: id) } }

    func keep(only ids: Set<DraftID>) { entries.withLock { held in held = held.filter { ids.contains($0.key) } } }
}
