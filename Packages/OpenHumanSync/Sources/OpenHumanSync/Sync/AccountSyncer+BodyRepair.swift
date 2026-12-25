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
        // Why: a run follows every write, so an active user would otherwise start a batch every few seconds
        if let last = bodyRepairAt, clock.now.timeIntervalSince(last) < settings.bodyRepairInterval.timeInterval {
            return 0
        }
        do {
            guard let batch = try store.bodyRepairBatch(account: account, scanLimit: Self.bodyRepairScan,
                                                            candidateLimit: cap) else { return 0 }
            var refreshed = 0
            var failed: [GmailMessageID] = []
            if !batch.candidates.isEmpty {
                bodyRepairAt = clock.now
                let response = try await api.getMessages(ids: batch.candidates.map(\.rawValue), format: .full,
                                                        metadataHeaders: [], priority: .sync)
                let results = try await BodyPartFetcher.fill(response, api: api, priority: .sync, log: log,
                                                             account: account,
                                                             only: Set(batch.withStoredBody.map(\.rawValue)))
                var upserts: [MessageUpsert] = []
                var gone: [GmailMessageID] = []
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
                        if Self.retriesLater(error) { failed.append(GmailMessageID(item.id)) }
                    }
                }
                if !upserts.isEmpty {
                    refreshed = try store.applyBodyRepair(upserts, account: account)
                }
                if !gone.isEmpty {
                    // Why: a 404 may come from a replica behind; what is not proven gone is tried again like a failure
                    do {
                        let checked = try await BodyFetcher.deleteIfProvenGone(gone, account: account, store: store,
                                                                               api: api, priority: .sync, log: log)
                        failed += checked.kept
                    } catch let error where BodyFetcher.isRateLimit(error) {
                        // Why: a rate limit keeps the rows, tried again like a rate-limited download
                        failed += gone
                    }
                }
            }
            if refreshed > 0 { log.info("account \(account.rawValue): body repair rewrote \(refreshed) message(s)") }
            // Why: the pass moves on either way; only the failed messages are tried again, and only a few times
            if !failed.isEmpty {
                if batch.attempts + 1 < max(settings.failedItemAttempts, 1) {
                    try store.retryBodyRepairBatch(batch, failed: failed, account: account)
                    return refreshed
                }
                log.notice("account \(account.rawValue): body repair gave up on \(failed.count) message(s)")
            }
            try store.completeBodyRepairBatch(batch, account: account)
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
