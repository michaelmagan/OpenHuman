import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanMIME
import OpenHumanStore

// What happened to each message or thread a fetch asked Gmail for, so one item Gmail keeps failing on cannot hold
// sync in place forever.
struct ItemOutcomes {
    struct Failure {
        var kind: SyncFailedItem.Kind
        var id: String
        var error: Error
        var threadID: String?
        var historyID: HistoryID?
    }

    var failures: [Failure] = []
    var succeeded: [(kind: SyncFailedItem.Kind, id: String)] = []

    mutating func fail(_ kind: SyncFailedItem.Kind, _ id: String, _ error: Error, threadID: String? = nil,
                       historyID: HistoryID? = nil) {
        failures.append(Failure(kind: kind, id: id, error: error, threadID: threadID, historyID: historyID))
    }

    mutating func succeed(_ kind: SyncFailedItem.Kind, _ id: String) { succeeded.append((kind: kind, id: id)) }

    mutating func formUnion(_ other: ItemOutcomes) {
        failures += other.failures
        succeeded += other.succeeded
    }

    var firstError: Error? { failures.first?.error }

    // An auth, quota or network failure is about the account, not the item: the run stops at once as before
    var firstAccountError: Error? { failures.first { !AccountSyncer.isItemFault($0.error) }?.error }
}

// Sync waits on failing items instead of skipping more of them: many were skipped lately (an outage looks like
// this), or the list of skipped items is full. History is held, so nothing is lost while it waits.
public struct SyncItemsHeld: Error, Equatable, Sendable {
    public var count: Int

    public init(count: Int) { self.count = count }
}

// Gmail answered 404 for a message that is not proven deleted: it may be new to the replica that answered. It is
// recorded as a failing item that is skipped at once, so history moves on and `retryFailedItems` fetches it again
// until it is stored, deleted by history, or retired; it is never deleted on that answer alone
struct MessageNotProvenGone: Error, Equatable, Sendable {}

extension AccountSyncer {
    // The most retired items kept for Diagnostics and "fetch again"; the oldest go first
    static let retiredItemsKept = 500
    // A failing thread item first failed this long ago is past any replica lag, so a 404 on its retry deletes its rows
    static let threadGoneAfterFailingFor: TimeInterval = 3_600

    static func isItemFault(_ error: Error) -> Bool {
        switch error {
        case is SyncItemsHeld, is MessageNotProvenGone:
            return true
        case GmailError.server, GmailError.decoding, GmailError.badRequest, GmailError.preconditionFailed,
             GmailError.payloadTooLarge:
            return true
        // Why: a message that does not map or parse says nothing about the account; as an account failure it would
        // stop every run
        case is GmailMapperError, is MIMEError:
            return true
        default:
            return false
        }
    }

    static func failedItemKey(_ kind: SyncFailedItem.Kind, _ id: String) -> String { "\(kind.rawValue):\(id)" }

    func loadFailedItems() throws -> [String: SyncFailedItem] {
        if let failedItems { return failedItems }
        var loaded: [String: SyncFailedItem] = [:]
        for item in try store.syncFailedItems(account: account) {
            loaded[Self.failedItemKey(item.kind, item.gmailID)] = item
        }
        failedItems = loaded
        return loaded
    }

    // Retired items move to the retired list in the same write, so one is never in both lists or in neither
    private func saveFailedItems(_ items: [String: SyncFailedItem], retiring: [SyncFailedItem] = []) throws {
        let ordered = items.values.sorted { ($0.kind.rawValue, $0.gmailID) < ($1.kind.rawValue, $1.gmailID) }
        if retiring.isEmpty {
            try store.setSyncFailedItems(ordered, account: account)
        } else {
            var retired: [String: SyncFailedItem] = [:]
            for item in try store.syncRetiredItems(account: account) + retiring {
                retired[Self.failedItemKey(item.kind, item.gmailID)] = item
            }
            let kept = retired.values
                .sorted { ($0.retiredAt ?? .distantPast, $0.kind.rawValue, $0.gmailID)
                    > ($1.retiredAt ?? .distantPast, $1.kind.rawValue, $1.gmailID) }
                .prefix(Self.retiredItemsKept)
            try store.setSyncFailedItems(ordered, retired: Array(kept), account: account)
        }
        failedItems = items
    }

    // Takes out skipped items still failing `failedItemRetireAfter` after their first failure and returns them, for
    // the caller to save to the retired list. Nothing else is ever dropped: a full list holds sync instead (see
    // `settleItemOutcomes`).
    func retireFailedItems(_ items: inout [String: SyncFailedItem], now: Date) throws -> [SyncFailedItem] {
        let age = settings.failedItemRetireAfter.timeInterval
        let due = items.values.filter { $0.skipped && now.timeIntervalSince($0.firstFailedAt) >= age }
            .sorted { ($0.kind.rawValue, $0.gmailID) < ($1.kind.rawValue, $1.gmailID) }
        guard !due.isEmpty else { return [] }
        // Why: the list is what keeps a running resync's sweep away from rows the walk could not refresh; a retired
        // item's rows are still on Gmail, so they move into the current generation before the item leaves the list
        try store.retainGeneration(account: account,
                                   gmailMessageIDs: due.filter { $0.kind == .message }.map { GmailMessageID($0.gmailID) },
                                   gmailThreadIDs: due.filter { $0.kind == .thread }.map { GmailThreadID($0.gmailID) },
                                   generation: try store.syncStatus(account: account).generation)
        var retired: [SyncFailedItem] = []
        for var item in due {
            items.removeValue(forKey: Self.failedItemKey(item.kind, item.gmailID))
            item.retiredAt = now
            retired.append(item)
        }
        let shown = retired.prefix(20).map { "\($0.kind.rawValue):\($0.gmailID) (\($0.errorCode))" }
        let days = Int(settings.failedItemRetireAfter.timeInterval / 86_400)
        let detail = "\(retired.count) item(s) still failing after \(days) days are no longer retried: "
            + shown.joined(separator: ", ") + (retired.count > shown.count ? ", ..." : "")
        log.notice("account \(account.rawValue): \(detail)")
        appendLog("failed_items", now, now, outcome: "retired", units: 0, requests: 0, Counts(),
                  errorCode: "failed_items_retired", detail: detail)
        return retired
    }

    // Puts every retired item back in the list to be fetched again, a few per run; returns how many. Each comes back
    // skipped, so it never holds history, and with a fresh first failure, so it gets the full time again.
    @discardableResult
    public func fetchRetiredItemsAgain() throws -> Int {
        let retired = try store.syncRetiredItems(account: account)
        guard !retired.isEmpty else { return 0 }
        var items = try loadFailedItems()
        let now = clock.now
        var added = 0
        for old in retired {
            let key = Self.failedItemKey(old.kind, old.gmailID)
            guard items[key] == nil else { continue }
            items[key] = SyncFailedItem(kind: old.kind, gmailID: old.gmailID, attempts: max(settings.failedItemAttempts, 1),
                                        errorCode: old.errorCode, firstFailedAt: now, lastFailedAt: .distantPast,
                                        skipped: true, skippedAt: nil, threadID: old.threadID, historyID: old.historyID)
            added += 1
        }
        let ordered = items.values.sorted { ($0.kind.rawValue, $0.gmailID) < ($1.kind.rawValue, $1.gmailID) }
        try store.setSyncFailedItems(ordered, retired: [], account: account)
        failedItems = items
        log.notice("account \(account.rawValue): \(added) retired item(s) will be fetched again")
        return added
    }

    // Records the failures and forgets items that came back. Throws the first failure sync still waits on: an account
    // error, or an item that has not yet failed `failedItemAttempts` times in a row. After that the item is skipped
    // (history moves past it) and stays recorded for `retryFailedItems`, unless the outage brake holds it: more than
    // `failedItemBurstLimit` items skipped within `failedItemBurstWindow`, or `failedItemCap` skipped items recorded.
    // A held item throws `SyncItemsHeld`, so the status can say why sync waits.
    func settleItemOutcomes(_ outcomes: ItemOutcomes) throws {
        if let error = outcomes.firstAccountError { throw error }
        var items = try loadFailedItems()
        guard !outcomes.failures.isEmpty || !items.isEmpty else { return }
        var changed = false
        for (kind, id) in outcomes.succeeded {
            if items.removeValue(forKey: Self.failedItemKey(kind, id)) != nil { changed = true }
        }
        let now = clock.now
        // Why: an item due to retire frees its place before the brake counts, so a full list of old items does not
        // hold this batch for a run
        var retired = try retireFailedItems(&items, now: now)
        if !retired.isEmpty { changed = true }
        var retiredIndex: [String: Int] = [:]
        for (index, item) in retired.enumerated() { retiredIndex[Self.failedItemKey(item.kind, item.gmailID)] = index }
        // Why: an item retired in an earlier call that fails again is the same case: it stays retired with the failure
        // recorded, instead of coming back unskipped in both lists to hold history
        if !outcomes.failures.isEmpty {
            let failing = Set(outcomes.failures.map { Self.failedItemKey($0.kind, $0.id) })
            for item in try store.syncRetiredItems(account: account) {
                let key = Self.failedItemKey(item.kind, item.gmailID)
                guard failing.contains(key), retiredIndex[key] == nil, items[key] == nil else { continue }
                retiredIndex[key] = retired.count
                retired.append(item)
            }
        }
        let windowStart = now.addingTimeInterval(-settings.failedItemBurstWindow.timeInterval)
        var recentSkips = items.values.filter { $0.skipped && ($0.skippedAt ?? .distantPast) >= windowStart }.count
        // Why: only items this brake skipped count toward the cap; one put back by "fetch again" has no skip time and
        // was already counted once, so it cannot make the cap bind before the burst limit
        var skippedCount = items.values.filter { $0.skipped && $0.skippedAt != nil }.count
        var held = 0
        var blocking: Error?
        for failure in outcomes.failures {
            let key = Self.failedItemKey(failure.kind, failure.id)
            let code = Self.code(failure.error)
            if let index = retiredIndex[key] {
                // Why: an item retired in this call or an earlier one that failed again stays retired with the new
                // failure recorded; made anew it would be in both lists, unskipped, and hold history again
                retired[index].attempts += 1
                retired[index].errorCode = code
                retired[index].lastFailedAt = now
                retired[index].threadID = failure.threadID ?? retired[index].threadID
                retired[index].historyID = failure.historyID ?? retired[index].historyID
                changed = true
                continue
            }
            var item = items[key] ?? SyncFailedItem(kind: failure.kind, gmailID: failure.id, attempts: 0, errorCode: code,
                                                    firstFailedAt: now, lastFailedAt: now, skipped: false)
            item.attempts += 1
            item.errorCode = code
            item.lastFailedAt = now
            item.threadID = failure.threadID ?? item.threadID
            item.historyID = failure.historyID ?? item.historyID
            if !item.skipped, failure.error is MessageNotProvenGone {
                // Why: a 404 that is not proven is routine (a replica behind, or a draft discarded whose delete is in
                // history not yet read), not an outage. It is skipped at once, so it neither holds history nor shows as
                // a sync failure, and with no skip time it does not count toward the brake, so a bulk purge cannot
                // stall sync. It stays recorded with its thread and history, so the retry fetches it again
                item.skipped = true
            } else if !item.skipped, item.attempts >= max(settings.failedItemAttempts, 1) {
                // Why: many skips in a short time look like an outage, not a few bad items; waiting keeps the history
                // replayable. The window lets old permanent failures age out of the count, so they never stall sync
                if recentSkips < max(settings.failedItemBurstLimit, 1), skippedCount < max(settings.failedItemCap, 1) {
                    item.skipped = true
                    item.skippedAt = now
                    recentSkips += 1
                    skippedCount += 1
                    log.notice("account \(account.rawValue): \(failure.kind.rawValue) \(failure.id) skipped after "
                               + "\(item.attempts) failures (\(code)); it will be retried")
                } else {
                    held += 1
                }
            }
            if !item.skipped { blocking = blocking ?? failure.error }
            items[key] = item
            changed = true
        }
        if changed { try saveFailedItems(items, retiring: retired) }
        if held > 0 {
            log.notice("account \(account.rawValue): \(held) failing item(s) not skipped (\(recentSkips) skipped in the "
                       + "last \(Int(settings.failedItemBurstWindow.timeInterval / 3_600)) h, \(skippedCount) recorded); "
                       + "sync waits for them")
            throw SyncItemsHeld(count: held)
        }
        if let blocking { throw blocking }
    }

    func failedItemIsDue(_ item: SyncFailedItem, now: Date) -> Bool {
        let over = item.attempts - max(settings.failedItemAttempts, 1)
        guard over >= 0 else { return true }
        let wait = settings.failedItemRetryDelay.timeInterval * Double(1 << min(over, 7))
        return now.timeIntervalSince(item.lastFailedAt) >= wait
    }

    // Fetches recorded items again, a few per run. Never fails the run: what still fails stays recorded.
    func retryFailedItems(generation: Int, tombstone: HistoryID) async throws -> Counts {
        let now = clock.now
        var items = try loadFailedItems()
        let retired = try retireFailedItems(&items, now: now)
        if !retired.isEmpty { try saveFailedItems(items, retiring: retired) }
        let due = items.values
            .filter { failedItemIsDue($0, now: now) }
            .sorted { ($0.lastFailedAt, $0.gmailID) < ($1.lastFailedAt, $1.gmailID) }
            .prefix(max(settings.failedItemRetriesPerRun, 0))
        guard !due.isEmpty else { return Counts() }
        var counts = Counts()
        do {
            let messages = due.filter { $0.kind == .message }.map(\.gmailID)
            let threads = due.filter { $0.kind == .thread }.map(\.gmailID)
            var outcomes = ItemOutcomes()
            if !messages.isEmpty {
                var fetched: [GmailMessage] = []
                defer {
                    applyMuteRule(fetched)
                    applyBlockRule(fetched)
                }
                // Why: Gmail may answer without the thread or history id; the page that listed the message had them
                var hints = FetchHints()
                for item in due where item.kind == .message {
                    hints.threadIDs[item.gmailID] = item.threadID
                    hints.historyIDs[item.gmailID] = item.historyID
                }
                counts += try await fetchMessagesFull(messages, generation: generation, tombstone: tombstone,
                                                      hints: hints, fetched: &fetched, outcomes: &outcomes)
            }
            if !threads.isEmpty {
                // Why: a thread that has failed for longer than any replica lag and now answers 404 is gone; kept, its
                // rows could outlive a resync that retained them while it failed
                let longFailing = Set(due.filter {
                    $0.kind == .thread && now.timeIntervalSince($0.firstFailedAt) >= Self.threadGoneAfterFailingFor
                }.map(\.gmailID))
                let result = try await fetchThreadChunk(threads, generation: generation, priority: .sync, sweep: false,
                                                        tombstone: tombstone, goneIfNotFound: longFailing)
                counts += result.counts
                outcomes.formUnion(result.outcomes)
            }
            do {
                try settleItemOutcomes(outcomes)
            } catch let error where Self.isItemFault(error) {
                // Why: an item that has not reached the skip threshold yet was counted; the run itself is fine
            }
            log.info("account \(account.rawValue): retried \(due.count) failed item(s)")
        } catch {
            if Self.code(error) == "cancelled" { throw error }
            log.notice("account \(account.rawValue): retry of failed items stopped (\(Self.code(error)))")
        }
        return counts
    }

    // Why: a resync sweep removes what the walk did not touch, and a recorded item was not touched because Gmail failed
    func retainFailedItems(generation: Int) throws {
        let items = try loadFailedItems().values
        guard !items.isEmpty else { return }
        try store.retainGeneration(account: account,
                                   gmailMessageIDs: items.filter { $0.kind == .message }.map { GmailMessageID($0.gmailID) },
                                   gmailThreadIDs: items.filter { $0.kind == .thread }.map { GmailThreadID($0.gmailID) },
                                   generation: generation)
    }
}
