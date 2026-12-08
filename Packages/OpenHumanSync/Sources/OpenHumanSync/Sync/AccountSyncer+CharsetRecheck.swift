import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanStore

extension AccountSyncer {
    static let charsetRecheckScan = 500

    // Why: mail stored before UTF-8 under a Western charset label was read as UTF-8 can show "â€™". The store names
    // likely messages once; they are downloaded again so the server's bytes are decoded anew, never patched locally.
    @discardableResult
    func recheckCharsets() async throws -> Int {
        let cap = settings.charsetRechecksPerRun
        guard cap > 0 else { return 0 }
        do {
            guard let batch = try store.charsetRecheckBatch(account: account, scanLimit: Self.charsetRecheckScan,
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
                    let generation = try store.syncStatus(account: account).generation
                    refreshed = try store.upsertMessages(upserts, account: account, generation: generation).updated
                }
                if !gone.isEmpty {
                    let tombstone = try store.syncStatus(account: account).historyID ?? HistoryID(0)
                    _ = try store.deleteMessages(gone, account: account, historyID: tombstone)
                }
                // The same window is read again next run; messages already refreshed no longer match
                if retryLater { return refreshed }
            }
            try store.completeCharsetRecheckBatch(batch, account: account)
            if refreshed > 0 { log.info("account \(account.rawValue): charset recheck refreshed \(refreshed) message(s)") }
            return refreshed
        } catch GmailError.cancelled {
            throw GmailError.cancelled
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            log.notice("account \(account.rawValue): charset recheck failed (\(Self.code(error)))")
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
