import Foundation
import OpenHumanCore
import OpenHumanStore
import Synchronization

struct SendLaterRunner: ScheduleRunner {
    let context: RunnerContext
    static let missedAfter: Duration = .seconds(24 * 3_600)
    static let attemptsPerDraft = 2
    // A due draft open in a composer waits for the composer to close, or for this long without a new saved version
    static let editingGrace: Duration = .seconds(120)
    // A past-due draft whose changes never got an upload is flagged after this long
    static let unqueuedUploadGrace: Duration = .seconds(300)
    private let log = Log(.scheduler)
    private let isDraftBeingEdited: @Sendable (DraftID) -> Bool
    private let holds = EditingHolds()

    init(_ context: RunnerContext, isDraftBeingEdited: @escaping @Sendable (DraftID) -> Bool = { _ in false }) {
        self.context = context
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
            if let reason = Self.localVerdict(draft, now: now) {
                holds.release(draft.id)
                try store.markScheduledSendNeedsAttention(draft.id, reason: reason)
                log.notice("account \(account.rawValue): scheduled send \(draft.id.rawValue) needs attention (\(reason))")
                context.emit(.scheduledSendNeedsConfirmation(draft.id))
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
                guard !heldForEditing(draft, now: now) else { break attempts }
                holds.release(id)
                _ = try store.send(id, undoWindow: .zero, origin: .scheduler)
                log.info("account \(account.rawValue): scheduled send \(id.rawValue) queued")
                queued = true
                break
            }
        }
        if queued { await context.pokeDrainer() }
    }

    // Sending while a composer has the draft open would send the last uploaded copy of a half-edited message. Wait
    // until the composer closes; a composer left open with no new saved version for editingGrace no longer holds it
    private func heldForEditing(_ draft: DraftListItem, now: Date) -> Bool {
        guard isDraftBeingEdited(draft.id) else {
            holds.release(draft.id)
            return false
        }
        let since = holds.note(draft.id, version: draft.localVersion, now: now)
        if now.timeIntervalSince(since) >= Self.editingGrace.timeInterval {
            log.notice("account \(context.account.rawValue): scheduled send \(draft.id.rawValue) open but idle; sending")
            return false
        }
        if since == now {
            log.info("account \(context.account.rawValue): scheduled send \(draft.id.rawValue) held while open in a composer")
        }
        return true
    }

    static func localVerdict(_ draft: DraftListItem, now: Date) -> String? {
        guard draft.origin == .user || draft.reviewState == .approved else { return "needs review" }
        if let sendAt = draft.sendAt, now.timeIntervalSince(sendAt) >= missedAfter.timeInterval { return "missed" }
        return nil
    }
}

// Per draft: the stored version seen while it was open in a composer, and since when that version has been unchanged
final class EditingHolds: Sendable {
    private let entries = Mutex<[DraftID: (version: Int, since: Date)]>([:])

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
