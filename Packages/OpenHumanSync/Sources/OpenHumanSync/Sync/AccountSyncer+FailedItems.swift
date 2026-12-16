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
    }

    var failures: [Failure] = []
    var succeeded: [(kind: SyncFailedItem.Kind, id: String)] = []

    mutating func fail(_ kind: SyncFailedItem.Kind, _ id: String, _ error: Error) {
        failures.append(Failure(kind: kind, id: id, error: error))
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

    // Records the failures and forgets items that came back. Throws the first failure sync still waits on: an account
    // error, or an item that has not yet failed `failedItemAttempts` times in a row. After that the item is skipped
    // (history moves past it) and stays recorded for `retryFailedItems`.
    func settleItemOutcomes(_ outcomes: ItemOutcomes) throws {
        if let error = outcomes.firstAccountError { throw error }
        var items = try loadFailedItems()
        guard !outcomes.failures.isEmpty || !items.isEmpty else { return }
        var changed = false
        for (kind, id) in outcomes.succeeded {
            if items.removeValue(forKey: Self.failedItemKey(kind, id)) != nil { changed = true }
        }
        let now = clock.now
        var skippedCount = items.values.filter(\.skipped).count
        var blocking: Error?
        for failure in outcomes.failures {
            let key = Self.failedItemKey(failure.kind, failure.id)
            let code = Self.code(failure.error)
            var item = items[key] ?? SyncFailedItem(kind: failure.kind, gmailID: failure.id, attempts: 0, errorCode: code,
                                                    firstFailedAt: now, lastFailedAt: now, skipped: false)
            item.attempts += 1
            item.errorCode = code
            item.lastFailedAt = now
            // Why: past the cap the failures look like an outage, not a few bad items; waiting keeps the history replayable
            if !item.skipped, item.attempts >= max(settings.failedItemAttempts, 1),
               skippedCount < settings.failedItemCap {
                item.skipped = true
                skippedCount += 1
                log.notice("account \(account.rawValue): \(failure.kind.rawValue) \(failure.id) skipped after "
                           + "\(item.attempts) failures (\(code)); it will be retried")
            }
            if !item.skipped { blocking = blocking ?? failure.error }
            items[key] = item
            changed = true
        }
        if changed { try saveFailedItems(items) }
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
        let due = try loadFailedItems().values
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
                counts += try await fetchMessagesFull(messages, generation: generation, tombstone: tombstone,
                                                      hints: FetchHints(), fetched: &fetched, outcomes: &outcomes)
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
