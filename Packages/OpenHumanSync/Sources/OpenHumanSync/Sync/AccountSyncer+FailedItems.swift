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

extension AccountSyncer {
    static func isItemFault(_ error: Error) -> Bool {
        switch error {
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

    private func saveFailedItems(_ items: [String: SyncFailedItem]) throws {
        let ordered = items.values.sorted { ($0.kind.rawValue, $0.gmailID) < ($1.kind.rawValue, $1.gmailID) }
        try store.setSyncFailedItems(ordered, account: account)
        failedItems = items
    }

    // Drops skipped items still failing `failedItemRetireAfter` after their first failure. Nothing else is ever dropped:
    // a full list holds sync instead (see `settleItemOutcomes`).
    func retireFailedItems(_ items: inout [String: SyncFailedItem], now: Date) throws -> Bool {
        let age = settings.failedItemRetireAfter.timeInterval
        let retired = items.values.filter { $0.skipped && now.timeIntervalSince($0.firstFailedAt) >= age }
            .sorted { ($0.kind.rawValue, $0.gmailID) < ($1.kind.rawValue, $1.gmailID) }
        guard !retired.isEmpty else { return false }
        // Why: the list is what keeps a running resync's sweep away from rows the walk could not refresh; a retired
        // item's rows are still on Gmail, so they move into the current generation before the item leaves the list
        try store.retainGeneration(account: account,
                                   gmailMessageIDs: retired.filter { $0.kind == .message }.map { GmailMessageID($0.gmailID) },
                                   gmailThreadIDs: retired.filter { $0.kind == .thread }.map { GmailThreadID($0.gmailID) },
                                   generation: try store.syncStatus(account: account).generation)
        for item in retired { items.removeValue(forKey: Self.failedItemKey(item.kind, item.gmailID)) }
        let shown = retired.prefix(20).map { "\($0.kind.rawValue):\($0.gmailID) (\($0.errorCode))" }
        let days = Int(settings.failedItemRetireAfter.timeInterval / 86_400)
        let detail = "\(retired.count) item(s) still failing after \(days) days are no longer retried: "
            + shown.joined(separator: ", ") + (retired.count > shown.count ? ", ..." : "")
        log.notice("account \(account.rawValue): \(detail)")
        appendLog("failed_items", now, now, outcome: "retired", units: 0, requests: 0, Counts(),
                  errorCode: "failed_items_retired", detail: detail)
        return true
    }

    // Records the failures and forgets items that came back. Throws the first failure sync still waits on: an account
    // error, or an item that has not yet failed `failedItemAttempts` times in a row. After that the item is skipped
    // (history moves past it) and stays recorded for `retryFailedItems`, unless the outage brake holds it: more than
    // `failedItemBurstLimit` items skipped within `failedItemBurstWindow`, or `failedItemCap` skipped items recorded.
    func settleItemOutcomes(_ outcomes: ItemOutcomes) throws {
        if let error = outcomes.firstAccountError { throw error }
        var items = try loadFailedItems()
        guard !outcomes.failures.isEmpty || !items.isEmpty else { return }
        var changed = false
        for (kind, id) in outcomes.succeeded {
            if items.removeValue(forKey: Self.failedItemKey(kind, id)) != nil { changed = true }
        }
        let now = clock.now
        let windowStart = now.addingTimeInterval(-settings.failedItemBurstWindow.timeInterval)
        var recentSkips = items.values.filter { $0.skipped && ($0.skippedAt ?? .distantPast) >= windowStart }.count
        var skippedCount = items.values.filter(\.skipped).count
        var held = 0
        var blocking: Error?
        for failure in outcomes.failures {
            let key = Self.failedItemKey(failure.kind, failure.id)
            let code = Self.code(failure.error)
            var item = items[key] ?? SyncFailedItem(kind: failure.kind, gmailID: failure.id, attempts: 0, errorCode: code,
                                                    firstFailedAt: now, lastFailedAt: now, skipped: false)
            item.attempts += 1
            item.errorCode = code
            item.lastFailedAt = now
            item.threadID = failure.threadID ?? item.threadID
            item.historyID = failure.historyID ?? item.historyID
            if !item.skipped, item.attempts >= max(settings.failedItemAttempts, 1) {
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
        if try retireFailedItems(&items, now: now) { changed = true }
        if changed { try saveFailedItems(items) }
        if held > 0 {
            log.notice("account \(account.rawValue): \(held) failing item(s) not skipped (\(recentSkips) skipped in the "
                       + "last \(Int(settings.failedItemBurstWindow.timeInterval / 3_600)) h, \(skippedCount) recorded); "
                       + "sync waits for them")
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
        if try retireFailedItems(&items, now: now) { try saveFailedItems(items) }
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
                let result = try await fetchThreadChunk(threads, generation: generation, priority: .sync, sweep: false,
                                                        tombstone: tombstone)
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
