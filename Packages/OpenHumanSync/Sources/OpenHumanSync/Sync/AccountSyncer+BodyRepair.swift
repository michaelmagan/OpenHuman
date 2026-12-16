import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanStore

extension AccountSyncer {
    static let bodyRepairScan = 500

    // Why: mail an earlier parser read wrong keeps showing "â€™", invisible apostrophes, doubled or empty bodies. The
    // store names likely messages once per repair version; they are downloaded again and parsed anew, never patched
    // locally, and only what reads differently is written.
    @discardableResult
    func repairBodies() async throws -> Int {
        let cap = settings.bodyRepairsPerRun
        guard cap > 0 else { return 0 }
        do {
            guard let batch = try store.bodyRepairBatch(account: account, scanLimit: Self.bodyRepairScan,
                                                            candidateLimit: cap) else { return 0 }
            var refreshed = 0
            if !batch.candidates.isEmpty {
                let results = try await api.getMessages(ids: batch.candidates.map(\.rawValue), format: .full,
                                                        metadataHeaders: [], priority: .sync)
                var upserts: [MessageUpsert] = []
                var gone: [GmailMessageID] = []
                var retryLater = false
                for item in results {
                    switch item.result {
                    case .success(let message):
                        let hadBody = batch.withStoredBody.contains(GmailMessageID(message.id))
                        do {
                            upserts.append(try GmailMapper.messageUpsert(message, includeBody: hadBody))
                        } catch {
                            log.notice("account \(account.rawValue): message \(message.id) skipped (\(Self.code(error)))")
                        }
                    case .failure(.notFound):
                        gone.append(GmailMessageID(item.id))
                    case .failure(let error):
                        if Self.retriesLater(error) { retryLater = true }
                    }
                }
                if !upserts.isEmpty {
                    refreshed = try store.applyBodyRepair(upserts, account: account)
                }
                if !gone.isEmpty {
                    let tombstone = try store.syncStatus(account: account).historyID ?? HistoryID(0)
                    _ = try store.deleteMessages(gone, account: account, historyID: tombstone)
                }
                // The same window is read again next run; messages already refreshed no longer match
                if retryLater { return refreshed }
            }
            try store.completeBodyRepairBatch(batch, account: account)
            if refreshed > 0 { log.info("account \(account.rawValue): body repair rewrote \(refreshed) message(s)") }
            return refreshed
        } catch GmailError.cancelled {
            throw GmailError.cancelled
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            log.notice("account \(account.rawValue): body repair failed (\(Self.code(error)))")
            return 0
        }
    }

    static func retriesLater(_ error: GmailError) -> Bool {
        switch error {
        case .rateLimited, .quotaBudgetExhausted, .dailyLimitExceeded, .server, .transport, .unauthorized,
             .reauthRequired, .cancelled:
            return true
        default:
            return false
        }
    }
}
