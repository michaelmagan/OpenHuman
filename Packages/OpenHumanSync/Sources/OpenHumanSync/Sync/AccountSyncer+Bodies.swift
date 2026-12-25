import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanStore

extension AccountSyncer {
    static let maxStuckBodies = 250

    public func bodySettingsChanged() {
        guard backfillTask == nil, backfillFinished else { return }
        backfillFinished = false
        startBackfill()
    }

    func backfillBodies(generation: Int) async throws {
        let horizon = clock.now.addingTimeInterval(-settings.bodyHorizon.timeInterval)
        let recent = try await bodyPass(newerThan: horizon, deep: false, generation: generation)
        if !recent.hadStuck { try store.updateSyncState(account: account) { $0.bodyBackfillComplete = true } }
        guard bodyPolicy().enabled else {
            broadcaster.update { $0.hold = nil }
            return
        }
        _ = try await bodyPass(newerThan: .distantPast, deep: true, generation: generation)
    }

    private func bodyPass(newerThan cutoff: Date, deep: Bool,
                          generation: Int) async throws -> (fetched: Int, hadStuck: Bool) {
        let started = clock.now
        let (units0, calls0) = (pacer.units, pacer.calls)
        var stuck = Set<GmailMessageID>()
        var counts = Counts()
        var fetched = 0
        var tally = deep ? try countBodies() : BodyCounts()
        var stored = tally.stored
        if deep {
            let total = Self.bodyTotal(tally, cap: bodyPolicy().maxMessages)
            broadcaster.update {
                $0.stage = .searchBodies
                $0.bodiesDone = tally.stored
                $0.bodiesTotal = total
            }
        } else {
            broadcaster.update { $0.stage = .bodies }
        }
        passes: while true {
            try await yieldToRuns(generation: generation)
            if deep {
                let policy = bodyPolicy()
                guard policy.enabled else { break passes }
                if let cap = policy.maxMessages, stored >= cap { break passes }
            }
            if stuck.count >= Self.maxStuckBodies { break passes }
            let raw = try store.messagesNeedingBodies(account: account, newerThan: cutoff, limit: 100 + stuck.count)
            let wanted = stuck.isEmpty ? raw : raw.filter { !stuck.contains($0) }
            if wanted.isEmpty { break }
            let size = max(settings.bodyChunk, 1)
            for start in stride(from: 0, to: min(wanted.count, 100), by: size) {
                try await waitForGate(generation: generation)
                var room = size
                if deep {
                    let policy = bodyPolicy()
                    guard policy.enabled else { break passes }
                    if let cap = policy.maxMessages { room = min(room, cap - stored) }
                    if room <= 0 { break passes }
                }
                let chunk = Array(wanted[start..<min(start + room, wanted.count, 100)])
                try await yieldToRuns(generation: generation)
                try await pace(BackfillPacer.cost(.getMessage, count: chunk.count), calls: chunk.count)
                let signpost = SyncSignposts.begin("bodies-page")
                let response = try await api.getMessages(ids: chunk.map(\.rawValue), format: .full, metadataHeaders: [],
                                                        priority: .backfill)
                SyncSignposts.end(signpost)
                let parts = BodyPartFetcher.requestCount(response)
                if parts > 0 { try await pace(BackfillPacer.cost(.getAttachment, count: parts), calls: parts) }
                let results = try await BodyPartFetcher.fill(response, api: api, priority: .backfill, log: log,
                                                             account: account)
                // Why: a body part that failed to download leaves its message for a later pass; one Gmail keeps
                // failing must not stop every pass at the same message
                let partFailed = Set(zip(response, results).compactMap { sent, filled -> String? in
                    guard case .success = sent.result, case .failure = filled.result else { return nil }
                    return filled.id
                })
                let saved = try BodyFetcher.store(results, account: account, store: store, log: log)
                fetched += saved
                stored += saved
                var gone: [GmailMessageID] = []
                var pauseError: Error?
                var abortError: Error?
                for item in results {
                    guard case .failure(let error) = item.result else { continue }
                    if case .notFound = error {
                        gone.append(GmailMessageID(item.id))
                    } else if rateLimitPause(error) != nil {
                        pauseError = pauseError ?? error
                    } else if Self.retriesLater(error), !partFailed.contains(item.id) {
                        abortError = abortError ?? error
                    } else {
                        stuck.insert(GmailMessageID(item.id))
                    }
                }
                var deleted = 0
                if !gone.isEmpty {
                    do {
                        let checked = try await BodyFetcher.deleteIfProvenGone(
                            gone, account: account, store: store, api: api, priority: .backfill, log: log,
                            pace: { method, count in
                                try await self.pace(BackfillPacer.cost(method, count: count), calls: count)
                            })
                        deleted = checked.deleted
                        counts.deleted += checked.deleted
                        // Why: not proven gone may be a replica behind; the next pass asks again
                        stuck.formUnion(checked.kept)
                    } catch let error where rateLimitPause(error) != nil {
                        // Why: the rows are kept and asked again after the pause, like a rate-limited download
                        pauseError = pauseError ?? error
                    }
                }
                if deep {
                    tally.stored = stored
                    tally.pending = max(tally.pending - saved - deleted, 0)
                    let total = Self.bodyTotal(tally, cap: bodyPolicy().maxMessages)
                    broadcaster.update {
                        $0.bodiesFetched += saved
                        $0.bodiesDone = tally.stored
                        $0.bodiesTotal = total
                    }
                } else if saved > 0 {
                    broadcaster.update { $0.bodiesFetched += saved }
                }
                if let pauseError { throw pauseError }
                if let abortError { throw abortError }
                noteBackfillProgress()
                if stuck.count >= Self.maxStuckBodies { break passes }
            }
        }
        counts.changed = fetched
        if pacer.calls > calls0 {
            appendLog("bodies", started, clock.now, outcome: "ok", units: pacer.units - units0,
                      requests: pacer.calls - calls0, counts, errorCode: nil, detail: deep ? "search" : nil)
        }
        return (fetched, !stuck.isEmpty)
    }

    private static func bodyTotal(_ counts: BodyCounts, cap: Int?) -> Int {
        let total = counts.stored + counts.pending
        return cap.map { min(total, $0) } ?? total
    }

    private func countBodies() throws -> BodyCounts {
        bodyCountQueries += 1
        return try store.bodyCounts(account: account)
    }

    func waitForGate(generation: Int) async throws {
        guard let gate else { return }
        while let hold = gate.hold(now: clock.now) {
            if broadcaster.current.hold != hold { broadcaster.update { $0.hold = hold } }
            try await clock.sleep(for: BackfillGate.recheck)
            try await yieldToRuns(generation: generation)
        }
        if broadcaster.current.hold != nil { broadcaster.update { $0.hold = nil } }
    }
}
