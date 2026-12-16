import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanStore

public struct BodyFetcher: Sendable {
    public let account: AccountID
    let store: any SyncStore
    let api: any GmailAPI
    let log = Log(.sync)

    public init(account: AccountID, store: any SyncStore, api: any GmailAPI) {
        self.account = account
        self.store = store
        self.api = api
    }

    @discardableResult
    public func ensureBodies(thread: ThreadRowID, priority: RequestPriority = .interactive) async throws -> Int {
        guard let detail = try store.threadDetail(thread) else { return 0 }
        let needed = detail.messages.filter { $0.bodyState == .none || $0.bodyState == .metadataOnly }
        guard !needed.isEmpty else { return 0 }
        if needed.count == 1 {
            return try await ensureBody(needed[0].gmailMessageID, priority: priority) ? 1 : 0
        }
        let wanted = Set(needed.map(\.gmailMessageID.rawValue))
        let threadID = detail.thread.ref.gmailThreadID
        // Read before the request, so a row written while it waits is not deleted on its answer
        let before = try store.messageVersions(account: account, gmailThreadIDs: [threadID])[threadID] ?? []
        do {
            let full = try await api.getThread(id: threadID.rawValue, format: .full, metadataHeaders: [],
                                               priority: priority)
            let messages = (full.messages ?? []).filter { wanted.contains($0.id) }
            let results = try await BodyPartFetcher.fill(
                messages.map { BatchItemResult(id: $0.id, result: Result<GmailMessage, GmailError>.success($0)) },
                api: api, priority: priority, log: log, account: account)
            let stored = try Self.store(results, account: account, store: store, log: log)
            let missing = wanted.subtracting(messages.map(\.id))
            let candidates = Self.provenGone(before.filter { missing.contains($0.gmailMessageID.rawValue) }, by: full)
            if !candidates.isEmpty, let threadHistory = Self.historyID(of: full) {
                do {
                    let notFound = try await Self.confirmNotFound(candidates.map(\.gmailMessageID), account: account,
                                                                  api: api, priority: priority, log: log)
                    let gone = candidates.filter { notFound.contains($0.gmailMessageID) }
                    if !gone.isEmpty {
                        _ = try store.deleteMessagesIfUnchanged(gone, account: account, historyID: threadHistory)
                    }
                } catch let error where Self.isRateLimit(error) {
                    // Why: the bodies are already stored, so the open succeeded; the rows stay until a later check or
                    // history says they are gone
                    log.notice("account \(account.rawValue): could not confirm \(candidates.count) missing message(s) "
                               + "(\(AccountSyncer.code(error))); kept")
                }
            }
            // Why: a message whose body part may still download keeps no body, and the caller sees why
            for item in results { if case .failure(let error) = item.result { throw error } }
            return stored
        } catch GmailError.notFound {
            // Why: the thread may be new to the replica that answered; a real deletion arrives through history
            log.notice("account \(account.rawValue): thread not found while fetching bodies; kept until history says so")
            return 0
        }
    }

    @discardableResult
    public func ensureBody(_ id: GmailMessageID, priority: RequestPriority = .interactive) async throws -> Bool {
        do {
            let fetched = try await api.getMessage(id: id.rawValue, format: .full, metadataHeaders: [], priority: priority)
            let message = try await BodyPartFetcher.fill(fetched, api: api, priority: priority, log: log,
                                                         account: account)
            return try Self.store([BatchItemResult(id: id.rawValue, result: .success(message))], account: account,
                                  store: store, log: log) == 1
        } catch GmailError.notFound {
            _ = try await Self.deleteIfProvenGone([id], account: account, store: store, api: api, priority: priority,
                                                  log: log)
            return false
        }
    }

    // Why: a 404 can come from a Gmail replica that has not seen a new message yet, and deleting on it would lose mail
    // still on Gmail. A row is deleted only when a fresh thread answer that has seen the row's history lacks it and a
    // fresh lookup of the message itself is not found either. The rest are returned as kept for the caller to try again
    // later; a real deletion still arrives through history. A rate limit is thrown, with nothing deleted, so the caller
    // pauses as for any other request. `pace` is charged before each request.
    static func deleteIfProvenGone(_ ids: [GmailMessageID], account: AccountID, store: any SyncStore, api: any GmailAPI,
                                   priority: RequestPriority, log: Log,
                                   pace: @Sendable (GmailMethod, Int) async throws -> Void = { _, _ in })
        async throws -> (deleted: Int, kept: [GmailMessageID]) {
        guard !ids.isEmpty else { return (0, []) }
        let before = try store.messageVersions(account: account, gmailMessageIDs: ids)
        guard !before.isEmpty else { return (0, []) }
        let stored = Set(before.values.flatMap { $0.map(\.gmailMessageID) })
        let answers = try await freshThreads(before.keys.map(\.rawValue), checking: ids.count, account: account,
                                             api: api, priority: priority, log: log, pace: pace)
        var candidates: [(threadHistory: HistoryID, versions: [StoredMessageVersion])] = []
        for thread in before.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            guard let answer = answers[thread.rawValue], let threadHistory = historyID(of: answer) else { continue }
            let gone = provenGone(before[thread] ?? [], by: answer)
            if !gone.isEmpty { candidates.append((threadHistory, gone)) }
        }
        let notFound = try await confirmNotFound(candidates.flatMap { $0.versions.map(\.gmailMessageID) },
                                                 account: account, api: api, priority: priority, log: log, pace: pace)
        var deleted = 0
        var proven = Set<GmailMessageID>()
        for candidate in candidates {
            let gone = candidate.versions.filter { notFound.contains($0.gmailMessageID) }
            guard !gone.isEmpty else { continue }
            deleted += try store.deleteMessagesIfUnchanged(gone, account: account,
                                                           historyID: candidate.threadHistory).updated
            proven.formUnion(gone.map(\.gmailMessageID))
        }
        let kept = ids.filter { stored.contains($0) && !proven.contains($0) }
        if !kept.isEmpty {
            log.notice("account \(account.rawValue): \(kept.count) message(s) not found but not proven deleted; kept")
        }
        return (deleted, kept)
    }

    // Why: a message a history page announced can 404 from a replica that has not seen it yet. With no stored row
    // there is no row history to hold a thread answer to, so the history the page saw the message at stands in for
    // it: a fresh answer for the thread the page named that has seen that history and lacks the message, and a fresh
    // lookup that does not find it either, prove it gone. Returns those ids with the answer's history; the rest are
    // not proven. A rate limit is thrown with nothing proven
    static func provenGoneUnstored(_ ids: [GmailMessageID], threadIDs: [String: String],
                                   seenAt: [String: HistoryID], account: AccountID, api: any GmailAPI,
                                   priority: RequestPriority, log: Log) async throws -> [GmailMessageID: HistoryID] {
        let known = ids.compactMap { id -> (id: GmailMessageID, thread: String, seen: HistoryID)? in
            guard let thread = threadIDs[id.rawValue], let seen = seenAt[id.rawValue], seen.rawValue != 0 else {
                return nil
            }
            return (id, thread, seen)
        }
        guard !known.isEmpty else { return [:] }
        let answers = try await freshThreads(known.map { $0.thread }, checking: known.count, account: account, api: api,
                                             priority: priority, log: log)
        var candidates: [GmailMessageID: HistoryID] = [:]
        for item in known {
            guard let answer = answers[item.thread], let threadHistory = historyID(of: answer),
                  item.seen <= threadHistory,
                  !(answer.messages ?? []).contains(where: { $0.id == item.id.rawValue }) else { continue }
            candidates[item.id] = threadHistory
        }
        let notFound = try await confirmNotFound(Array(candidates.keys), account: account, api: api,
                                                 priority: priority, log: log)
        return candidates.filter { notFound.contains($0.key) }
    }

    // Fresh minimal answers for these threads, keyed by id. A thread that fails (a 404 included) has no answer, so
    // nothing in it is proven gone. A rate limit or cancellation is thrown
    private static func freshThreads(_ threadIDs: [String], checking count: Int, account: AccountID, api: any GmailAPI,
                                     priority: RequestPriority, log: Log,
                                     pace: @Sendable (GmailMethod, Int) async throws -> Void = { _, _ in })
        async throws -> [String: GmailThread] {
        let ids = Array(Set(threadIDs)).sorted()
        guard !ids.isEmpty else { return [:] }
        var answers: [String: GmailThread] = [:]
        do {
            try await pace(.getThread, ids.count)
            let results = try await api.getThreads(ids: ids, format: .minimal, metadataHeaders: [], priority: priority)
            for item in results {
                switch item.result {
                case .success(let thread): answers[item.id] = thread
                case .failure(let error): if passesOn(error) { throw error }
                }
            }
        } catch let error where passesOn(error) {
            throw error
        } catch {
            log.notice("account \(account.rawValue): could not check \(count) missing message(s) "
                       + "(\(AccountSyncer.code(error))); kept")
        }
        return answers
    }

    // Why: a message Gmail moved to another thread is missing from its old thread's answer but still on Gmail; only
    // a fresh lookup of the message itself that is not found says it is gone. Returns the ids not found
    static func confirmNotFound(_ ids: [GmailMessageID], account: AccountID, api: any GmailAPI,
                                priority: RequestPriority, log: Log,
                                pace: @Sendable (GmailMethod, Int) async throws -> Void = { _, _ in })
        async throws -> Set<GmailMessageID> {
        guard !ids.isEmpty else { return [] }
        var notFound = Set<GmailMessageID>()
        do {
            try await pace(.getMessage, ids.count)
            let results = try await api.getMessages(ids: ids.map(\.rawValue).sorted(), format: .minimal,
                                                    metadataHeaders: [], priority: priority)
            for item in results {
                switch item.result {
                case .success: continue
                case .failure(.notFound): notFound.insert(GmailMessageID(item.id))
                case .failure(let error): if passesOn(error) { throw error }
                }
            }
        } catch let error where passesOn(error) {
            throw error
        } catch {
            log.notice("account \(account.rawValue): could not confirm \(ids.count) missing message(s) "
                       + "(\(AccountSyncer.code(error))); kept")
            return []
        }
        return notFound
    }

    // A rate limit the caller pauses for, as with any other request
    static func isRateLimit(_ error: Error) -> Bool {
        switch error {
        case GmailError.rateLimited, GmailError.quotaBudgetExhausted, GmailError.dailyLimitExceeded: return true
        default: return false
        }
    }

    private static func passesOn(_ error: Error) -> Bool {
        switch error {
        case GmailError.cancelled, is CancellationError: return true
        default: return isRateLimit(error)
        }
    }

    // The rows a thread answer lacks although it has seen their history. History id 0 means unknown, never older
    static func provenGone(_ versions: [StoredMessageVersion], by answer: GmailThread) -> [StoredMessageVersion] {
        guard let threadHistory = historyID(of: answer) else { return [] }
        let present = Set((answer.messages ?? []).map(\.id))
        return versions.filter {
            !present.contains($0.gmailMessageID.rawValue) && $0.historyID.rawValue != 0 && $0.historyID <= threadHistory
        }
    }

    static func historyID(of thread: GmailThread) -> HistoryID? {
        thread.historyId.flatMap { UInt64($0) }.map { HistoryID($0) }
    }

    @discardableResult
    static func store(_ results: [BatchItemResult<GmailMessage>], account: AccountID, store: any SyncStore,
                      log: Log) throws -> Int {
        var bodies: [(GmailMessageID, MessageBodyUpsert, [AttachmentUpsert])] = []
        do {
            let signpost = SyncSignposts.begin("parse-bodies")
            defer { SyncSignposts.end(signpost) }
            for item in results {
                guard case .success(let message) = item.result else { continue }
                do {
                    let upsert = try GmailMapper.messageUpsert(message, includeBody: true)
                    if let body = upsert.body { bodies.append((upsert.gmailMessageID, body, upsert.attachments ?? [])) }
                } catch {
                    log.notice("account \(account.rawValue): body of \(message.id) failed to parse")
                    try store.markBodyFailed(GmailMessageID(message.id), account: account, reason: "parse")
                }
            }
        }
        if !bodies.isEmpty { try store.storeBodies(bodies, account: account) }
        return bodies.count
    }
}
