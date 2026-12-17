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
    private let holds = EditingHolds()
    // Why: what kept a due draft from going out (an open composer, a Discard or Delete still in its undo window, the
    // held-open limit) lives in memory and is gone after a crash, a quit or a rebuilt runtime. A draft that was already
    // due when this runner started may be one of those, so it is flagged for the person instead of sent with no undo.
    // Nil for a runner that sends due drafts whenever it started, as a background refresh's one-off pass does
    private let startedAt: Date?

    init(_ context: RunnerContext, startedAt: Date? = nil,
         isDraftBeingEdited: @escaping @Sendable (DraftID) -> Bool = { _ in false }) {
        self.context = context
        self.startedAt = startedAt
        self.isDraftBeingEdited = isDraftBeingEdited
    }

    var kind: ScheduleKind { .sendLater }

    func nextDue(account: AccountID, now: Date) async throws -> Date? {
        try context.store.nextDueTime(account: account, kinds: [.sendLater])
            .map { $0.addingTimeInterval(context.jitter.timeInterval) }
    }

    func reconcile(account: AccountID, now: Date) async throws {
        let store = context.store
        let cutoff = now.addingTimeInterval(-context.jitter.timeInterval)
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
            let local = Self.localVerdict(draft, now: now) ?? startVerdict(draft)
            if let reason = local ?? heldOpenVerdict(draft, now: now) {
                holds.release(draft.id)
                holds.forget(draft.id)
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
                guard let draft = try currentDue(id), Self.localVerdict(draft, now: now) == nil,
                      startVerdict(draft) == nil else { break }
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
                holds.forget(id)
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
                holds.forget(draft.id)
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

    // Due before this runner started: it came due while Mail was not running here, or while its claims were lost
    private func startVerdict(_ draft: DraftListItem) -> String? {
        guard let startedAt, let sendAt = draft.sendAt, sendAt < startedAt else { return nil }
        return Self.missedReason
    }

    // Stored as "scheduled time passed while Mail was closed"
    static let missedReason = "missed"

    static func localVerdict(_ draft: DraftListItem, now: Date) -> String? {
        guard draft.origin == .user || draft.reviewState == .approved else { return "needs review" }
        if let sendAt = draft.sendAt, now.timeIntervalSince(sendAt) >= missedAfter.timeInterval { return missedReason }
        return nil
    }
}

// Per draft: the stored version seen while it was open in a composer, and since when that version has been unchanged.
// Separately, the send time whose hold was announced: kept after the composer closes, so a draft held past its limit is
// still known as held open when it next comes up, and announced as new only once per send time. Forgotten when the
// hold ends within its limit
final class EditingHolds: Sendable {
    private let entries = Mutex<[DraftID: (version: Int, since: Date)]>([:])
    private let announcements = Mutex<[DraftID: (sendAt: Date, at: Date)]>([:])

    func announce(_ id: DraftID, sendAt: Date, now: Date) -> Bool {
        announcements.withLock { held in
            guard held[id]?.sendAt != sendAt else { return false }
            held[id] = (sendAt, now)
            return true
        }
    }

    // When the hold of this send time was announced, if it was
    func announced(_ id: DraftID, sendAt: Date) -> Date? {
        announcements.withLock { held in held[id].flatMap { $0.sendAt == sendAt ? $0.at : nil } }
    }

    func forget(_ id: DraftID) { announcements.withLock { _ = $0.removeValue(forKey: id) } }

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
