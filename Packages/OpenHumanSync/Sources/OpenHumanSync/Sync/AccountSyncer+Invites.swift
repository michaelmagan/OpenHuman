import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanStore

extension AccountSyncer {
    // How long an invitation whose body part failed waits before it is checked again
    static let inviteSkipInterval: TimeInterval = 30 * 60

    @discardableResult
    func checkInvites() async throws -> Int {
        let cap = settings.inviteChecksPerRun
        guard cap > 0 else { return 0 }
        do {
            let now = clock.now
            inviteSkipped = inviteSkipped.filter { $0.value > now }
            let skipped = Set(inviteSkipped.keys)
            let raw = try store.messagesNeedingInviteCheck(account: account, limit: cap + skipped.count)
            let wanted = Array(raw.filter { !skipped.contains($0) }.prefix(cap))
            guard !wanted.isEmpty else { return 0 }
            let response = try await api.getMessages(ids: wanted.map(\.rawValue), format: .full, metadataHeaders: [],
                                                     priority: .sync)
            let results = try await BodyPartFetcher.fill(response, api: api, priority: .sync, log: log,
                                                         account: account)
            let partFailed = Set(zip(response, results).compactMap { sent, filled -> String? in
                guard case .success = sent.result, case .failure = filled.result else { return nil }
                return filled.id
            })
            let stored = try BodyFetcher.store(results, account: account, store: store, log: log)
            var gone: [GmailMessageID] = []
            for item in results {
                guard case .failure(let error) = item.result else { continue }
                if case .notFound = error {
                    gone.append(GmailMessageID(item.id))
                } else if partFailed.contains(item.id), rateLimitPause(error) == nil {
                    // Why: a body part Gmail keeps failing on would take a slot and requests on every run; the check
                    // waits a while, and the body pass or opening it may download it sooner. A failed message read is
                    // retried on the next run
                    inviteSkipped[GmailMessageID(item.id)] = now.addingTimeInterval(Self.inviteSkipInterval)
                }
            }
            if !gone.isEmpty {
                // Why: a 404 may come from a replica that has not seen the message yet, and a marker at the account's
                // history would refuse every later copy. Only a message proven gone is deleted; a kept one waits like
                // a failing part, so a message Gmail keeps answering 404 for does not cost requests on every run
                do {
                    let checked = try await BodyFetcher.deleteIfProvenGone(gone, account: account, store: store,
                                                                           api: api, priority: .sync, log: log)
                    for id in checked.kept {
                        inviteSkipped[id] = now.addingTimeInterval(Self.inviteSkipInterval)
                    }
                } catch let error where BodyFetcher.isRateLimit(error) {
                    // Why: nothing was deleted; the rows are asked again on a later run
                    log.notice("account \(account.rawValue): invite check could not confirm \(gone.count) missing "
                               + "message(s) (\(Self.code(error))); kept")
                }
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
