import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanStore

extension AccountSyncer {
    struct ThreadFetch {
        var counts = Counts()
        var threads: [String: GmailThread] = [:]
        var gone: [String] = []
        var outcomes = ItemOutcomes()
        var firstError: Error? { outcomes.firstError }
    }

    // Context from the history page, for messages Gmail returns without a field
    struct FetchHints {
        var threadIDs: [String: String] = [:]
        var historyIDs: [String: HistoryID] = [:]
        // A history the page saw the message at, for one it did not announce as added (a label change)
        var seenAt: [String: HistoryID] = [:]

        func seen(_ id: String) -> HistoryID? { historyIDs[id] ?? seenAt[id] }
    }

    func needingFetch(_ stubs: [GmailThread]) throws -> [String] {
        let pairs = stubs.compactMap { s in s.historyId.flatMap { UInt64($0) }.map { (GmailThreadID(s.id), HistoryID($0)) } }
        let needed = Set(try store.threadsNeedingFetch(account: account, stubs: pairs).map(\.rawValue))
        return stubs.filter { $0.historyId == nil || needed.contains($0.id) }.map(\.id)
    }

    // `paced` charges the backfill pacer for the lookups a sweep sends, as the caller charged it for the threads
    func fetchThreadChunk(_ ids: [String], generation: Int, priority: RequestPriority, sweep: Bool,
                          tombstone: HistoryID, paced: Bool = false) async throws -> ThreadFetch {
        var out = ThreadFetch()
        guard !ids.isEmpty else { return out }
        // Why: a run that stores a reply while this request waits must not see it deleted by this older answer
        let before = try sweep ? store.messageVersions(account: account, gmailThreadIDs: ids.map { GmailThreadID($0) })
                               : [:]
        let results = try await api.getThreads(ids: ids, format: .metadata, metadataHeaders: standardMetadataHeaders,
                                               priority: priority)
        var upserts: [MessageUpsert] = []
        for item in results {
            switch item.result {
            case .success(let thread):
                out.threads[item.id] = thread
                out.outcomes.succeed(.thread, item.id)
                let threadHistory = thread.historyId.flatMap { UInt64($0) }.map { HistoryID($0) }
                let fallback = GmailMapper.MessageFallback(threadID: thread.id, historyID: threadHistory ?? tombstone)
                for message in thread.messages ?? [] {
                    do {
                        upserts.append(try GmailMapper.messageUpsert(message, includeBody: false, fallback: fallback))
                        out.outcomes.succeed(.message, message.id)
                    } catch {
                        log.notice("account \(account.rawValue): message \(message.id) not stored (\(Self.code(error)))")
                        out.outcomes.fail(.message, message.id, error, threadID: thread.id,
                                          historyID: message.historyId.flatMap { UInt64($0) }.map { HistoryID($0) }
                                              ?? threadHistory)
                    }
                }
            case .failure(.notFound):
                out.gone.append(item.id)
                out.outcomes.succeed(.thread, item.id)
            case .failure(let error):
                out.outcomes.fail(.thread, item.id, error)
            }
        }
        if !upserts.isEmpty {
            let result = try store.upsertMessages(upserts, account: account, generation: generation)
            out.counts.added += result.inserted
            out.counts.changed += result.updated
            if !result.unknownLabelIDs.isEmpty { try await refreshLabels() }
        }
        if sweep {
            var candidates: [(historyID: HistoryID, versions: [StoredMessageVersion])] = []
            for (id, thread) in out.threads.sorted(by: { $0.key < $1.key }) {
                let present = Set((thread.messages ?? []).map(\.id))
                let threadHistory = thread.historyId.flatMap { UInt64($0) }.map { HistoryID($0) }
                // Why: a row stored in this generation with history newer than the answer was written after Gmail
                // built it (or by a replica the answer lags behind); its deletion, if real, arrives through history.
                // A row from before the resync is held to the answer: its deletion may lie in the expired history.
                // History id 0 means unknown (a sent copy stored from the send response alone), so it is not older
                let stale = (before[GmailThreadID(id)] ?? []).filter { row in
                    !present.contains(row.gmailMessageID.rawValue)
                        && (row.generation < generation
                            || threadHistory.map { row.historyID.rawValue != 0 && row.historyID <= $0 } == true)
                }
                if !stale.isEmpty { candidates.append((threadHistory ?? tombstone, stale)) }
            }
            // Why: a thread 404 may come from a replica that has not seen the thread yet, and there is no answer to
            // hold the rows to, so outside a resync they are kept; a real deletion arrives through history. A resync's
            // expired history cannot bring it, so a row from before the resync is held to the 404 as its sweep would
            // hold it; a row stored since may be news the answering replica has not seen
            for id in out.gone.sorted() {
                let rows = (before[GmailThreadID(id)] ?? []).filter { $0.generation < generation }
                if !rows.isEmpty { candidates.append((tombstone, rows)) }
            }
            out.counts.deleted += try await deleteConfirmedGone(candidates, priority: priority, paced: paced)
        }
        return out
    }

    // Why: a message Gmail moved to another thread is missing from its old thread's answer, and its old thread may
    // answer 404, but it is still on Gmail; deleted here with a marker, the copy the walk later reads from its new
    // thread would be refused. Only rows a direct lookup also does not find are deleted. The rest stay: the walk
    // stores them again under their new thread, and the resync's generation sweep removes any it never reaches.
    private func deleteConfirmedGone(_ candidates: [(historyID: HistoryID, versions: [StoredMessageVersion])],
                                     priority: RequestPriority, paced: Bool) async throws -> Int {
        let ids = candidates.flatMap { $0.versions.map(\.gmailMessageID) }
        guard !ids.isEmpty else { return 0 }
        let notFound: Set<GmailMessageID>
        do {
            notFound = try await BodyFetcher.confirmNotFound(
                ids, account: account, api: api, priority: priority, log: log,
                pace: { method, count in
                    if paced { try await self.pace(BackfillPacer.cost(method, count: count), calls: count) }
                })
        } catch let error where BodyFetcher.isRateLimit(error) {
            // Why: the threads are already stored; the rows wait for the generation sweep or a later check
            log.notice("account \(account.rawValue): could not confirm \(ids.count) missing message(s) "
                       + "(\(Self.code(error))); kept")
            return 0
        }
        var deleted = 0
        for candidate in candidates {
            let gone = candidate.versions.filter { notFound.contains($0.gmailMessageID) }
            guard !gone.isEmpty else { continue }
            deleted += try store.deleteMessagesIfUnchanged(gone, account: account,
                                                           historyID: candidate.historyID).updated
        }
        let kept = ids.count - notFound.count
        if kept > 0 {
            log.info("account \(account.rawValue): resync kept \(kept) message(s) missing from their thread; not "
                     + "proven deleted")
        }
        return deleted
    }

    // Item failures land in `outcomes` for the caller to settle; an account failure (auth, quota, network) throws.
    func fetchMessagesFull(_ ids: [String], generation: Int, tombstone: HistoryID, hints: FetchHints,
                           fetched: inout [GmailMessage], outcomes: inout ItemOutcomes) async throws -> Counts {
        var counts = Counts()
        let horizon = clock.now.addingTimeInterval(-settings.bodyHorizon.timeInterval)
        let response = try await api.getMessages(ids: ids, format: .full, metadataHeaders: [], priority: .sync)
        let withBodies = Set(response.compactMap { item -> String? in
            guard case .success(let message) = item.result,
                  (message.internalDateValue ?? .distantPast) >= horizon else { return nil }
            return message.id
        })
        let filled = try await BodyPartFetcher.fill(response, api: api, priority: .sync, log: log, account: account,
                                                    only: withBodies)
        var upserts: [MessageUpsert] = []
        var stored: [GmailMessage] = []
        var gone: [GmailMessageID] = []
        var local = ItemOutcomes()
        var withoutBody = Set<String>()
        for (sent, item) in zip(response, filled) {
            var result = item.result
            // Why: a body part that may download later must not be stored as a file in place of the body. The message
            // is stored without a body, so the body pass or opening it downloads the whole body again.
            if case .success(let message) = sent.result, case .failure(let error) = item.result {
                log.notice("account \(account.rawValue): body of \(message.id) deferred (\(Self.code(error)))")
                withoutBody.insert(message.id)
                result = .success(message)
            }
            switch result {
            case .success(let message):
                let inHorizon = (message.internalDateValue ?? .distantPast) >= horizon
                    && !withoutBody.contains(message.id)
                let fallback = GmailMapper.MessageFallback(threadID: hints.threadIDs[message.id],
                                                           historyID: hints.historyIDs[message.id] ?? tombstone)
                do {
                    let upsert = try GmailMapper.messageUpsert(message, includeBody: inHorizon, fallback: fallback)
                    upserts.append(upsert)
                    var arrived = message
                    arrived.threadId = upsert.gmailThreadID.rawValue
                    stored.append(arrived)
                    local.succeed(.message, message.id)
                } catch {
                    log.notice("account \(account.rawValue): message \(message.id) not stored (\(Self.code(error)))")
                    local.fail(.message, message.id, error, threadID: message.threadId ?? hints.threadIDs[message.id],
                               historyID: hints.historyIDs[message.id]
                                   ?? message.historyId.flatMap { UInt64($0) }.map { HistoryID($0) })
                }
            case .failure(.notFound):
                gone.append(GmailMessageID(item.id))
            case .failure(let error):
                local.fail(.message, item.id, error, threadID: hints.threadIDs[item.id],
                           historyID: hints.historyIDs[item.id])
            }
        }
        let firstSeen = try await fetchThreadsFirstSeen(upserts, generation: generation, tombstone: tombstone)
        counts += firstSeen.counts
        local.formUnion(firstSeen.outcomes)
        if !upserts.isEmpty {
            let result = try store.upsertMessages(upserts, account: account, generation: generation)
            fetched += stored
            counts.added += result.inserted
            counts.changed += result.updated
            if !result.unknownLabelIDs.isEmpty { try await refreshLabels() }
        }
        // Why: a finished backfill does not run again by itself, and its body pass is what fetches deferred bodies
        if !withoutBody.isEmpty { noteBodiesDeferred() }
        if let error = local.firstAccountError { throw error }
        if !gone.isEmpty {
            let settled = try await settleNotFound(gone, hints: hints)
            counts.deleted += settled.deleted
            for id in gone {
                if settled.proven.contains(id) {
                    local.succeed(.message, id.rawValue)
                } else {
                    local.fail(.message, id.rawValue, MessageNotProvenGone(), threadID: hints.threadIDs[id.rawValue],
                               historyID: hints.seen(id.rawValue))
                }
            }
        }
        outcomes.formUnion(local)
        return counts
    }

    // Why: a message a history page just announced can 404 from a replica that has not seen it yet. Deleting it, or
    // marking it deleted, on that answer alone loses it: the marker refuses it later and history has moved past it. A
    // 404 is applied only when proven (see `BodyFetcher`); the rest fail as items, so history waits and the next run
    // asks again (see `settleItemOutcomes`). A real deletion arrives through history.
    private func settleNotFound(_ ids: [GmailMessageID], hints: FetchHints) async throws
        -> (deleted: Int, proven: Set<GmailMessageID>) {
        let stored = try store.knownMessageIDs(account: account, among: ids)
        var proven = Set<GmailMessageID>()
        var deleted = 0
        let storedIDs = ids.filter { stored.contains($0) }
        if !storedIDs.isEmpty {
            let checked = try await BodyFetcher.deleteIfProvenGone(storedIDs, account: account, store: store, api: api,
                                                                   priority: .sync, log: log)
            deleted += checked.deleted
            let kept = Set(checked.kept)
            proven.formUnion(storedIDs.filter { !kept.contains($0) })
        }
        let unstored = ids.filter { !stored.contains($0) }
        if !unstored.isEmpty {
            var seenAt: [String: HistoryID] = [:]
            for id in unstored { seenAt[id.rawValue] = hints.seen(id.rawValue) }
            let gone = try await BodyFetcher.provenGoneUnstored(unstored, threadIDs: hints.threadIDs, seenAt: seenAt,
                                                                account: account, api: api, priority: .sync, log: log)
            // The marker sits at the answer that proved it, so a stale copy from an older answer is refused
            for (history, group) in Dictionary(grouping: gone.keys, by: { gone[$0] ?? HistoryID(0) })
                .sorted(by: { $0.key < $1.key }) {
                _ = try store.deleteMessages(group.sorted { $0.rawValue < $1.rawValue }, account: account,
                                             historyID: history)
            }
            proven.formUnion(gone.keys)
        }
        if proven.count < ids.count {
            log.notice("account \(account.rawValue): \(ids.count - proven.count) message(s) not found but not proven "
                       + "deleted; kept to fetch again")
        }
        return (deleted, proven)
    }

    // Why: a thread with no row may hold older messages the backfill has not stored, and thread actions would miss them
    private func fetchThreadsFirstSeen(_ upserts: [MessageUpsert], generation: Int,
                                       tombstone: HistoryID) async throws -> ThreadFetch {
        var out = ThreadFetch()
        guard !upserts.isEmpty, !(try store.syncStatus(account: account).backfillComplete) else { return out }
        var checked = Set<GmailThreadID>()
        var ids: [String] = []
        for upsert in upserts where checked.insert(upsert.gmailThreadID).inserted {
            if try store.thread(account: account, gmailThreadID: upsert.gmailThreadID) == nil {
                ids.append(upsert.gmailThreadID.rawValue)
            }
        }
        let size = max(settings.fetchChunk, 1)
        for start in stride(from: 0, to: ids.count, by: size) {
            let fetched = try await fetchThreadChunk(Array(ids[start..<min(start + size, ids.count)]), generation: generation,
                                                     priority: .sync, sweep: false, tombstone: tombstone)
            out.counts += fetched.counts
            out.outcomes.formUnion(fetched.outcomes)
            if let error = fetched.outcomes.firstAccountError { throw error }
        }
        return out
    }
}
