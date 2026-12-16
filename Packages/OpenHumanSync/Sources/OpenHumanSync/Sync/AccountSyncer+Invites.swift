import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanStore

extension AccountSyncer {
    @discardableResult
    func checkInvites() async throws -> Int {
        let cap = settings.inviteChecksPerRun
        guard cap > 0 else { return 0 }
        do {
            let skipped = inviteSkipped
            let raw = try store.messagesNeedingInviteCheck(account: account, limit: cap + skipped.count)
            let wanted = Array(raw.filter { !skipped.contains($0) }.prefix(cap))
            guard !wanted.isEmpty else { return 0 }
            let response = try await api.getMessages(ids: wanted.map(\.rawValue), format: .full, metadataHeaders: [],
                                                     priority: .sync)
            let results = try await BodyPartFetcher.fill(response, api: api, priority: .sync, log: log,
                                                         account: account)
            let stored = try BodyFetcher.store(results, account: account, store: store, log: log)
            var gone: [GmailMessageID] = []
            for item in results {
                guard case .failure(let error) = item.result else { continue }
                if case .notFound = error {
                    gone.append(GmailMessageID(item.id))
                } else if rateLimitPause(error) == nil {
                    // Why: a message Gmail keeps failing on would take a slot and requests on every run; the body
                    // pass or opening it still downloads it, and the next launch checks it again
                    inviteSkipped.insert(GmailMessageID(item.id))
                }
            }
            if !gone.isEmpty {
                // Gmail no longer has these: drop the local rows, or they would be requested on every run
                let tombstone = try store.syncStatus(account: account).historyID ?? HistoryID(0)
                _ = try store.deleteMessages(gone, account: account, historyID: tombstone)
            }
            log.info("account \(account.rawValue): invite check stored \(stored) of \(wanted.count) bodies")
            return stored
        } catch GmailError.cancelled {
            throw GmailError.cancelled
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            log.notice("account \(account.rawValue): invite check failed (\(Self.code(error)))")
            return 0
        }
    }
}
