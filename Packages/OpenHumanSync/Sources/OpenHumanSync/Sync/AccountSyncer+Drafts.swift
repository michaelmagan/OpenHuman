import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanStore

extension AccountSyncer {
    // Why: a failed fetch must never mark a draft discarded; a 404 means deleted meanwhile and is left out, other errors throw
    @discardableResult
    public func refreshDrafts() async throws -> Int {
        let started = clock.now
        let generation = try store.syncStatus(account: account).generation
        let uploadedBefore = try uploadedDrafts()
        var listed: [GmailDraft] = []
        var token: String?
        var calls = 0, units = 0
        repeat {
            let page = try await api.listDrafts(pageToken: token, q: nil, maxResults: 500)
            calls += 1
            units += QuotaCost.units(.listDrafts)
            listed += page.drafts ?? []
            token = page.nextPageToken
        } while token != nil

        var drafts: [RemoteDraftUpsert] = []
        var cache: [String: RemoteDraftUpsert] = [:]
        var messages: [MessageUpsert] = []
        var complete = true
        var deferred = false
        let horizon = clock.now.addingTimeInterval(-settings.bodyHorizon.timeInterval)
        for stub in listed {
            guard let messageID = stub.message?.id else { complete = false; continue }
            if let known = draftCache[stub.id], known.gmailMessageID.rawValue == messageID {
                drafts.append(known)
                cache[stub.id] = known
                continue
            }
            if let echo = draftEchoes?.entry(forDraftID: stub.id, messageID: messageID),
               try localDraftMatchesEcho(echo) {
                drafts.append(echo.remoteDraft)
                cache[stub.id] = echo.remoteDraft
                if (try store.message(account: account, gmailMessageID: echo.gmailMessageID)) == nil {
                    messages.append(echo.messageUpsert)
                }
                continue
            }
            let full: GmailDraft
            do {
                full = try await api.getDraft(id: stub.id, format: .full)
                calls += 1
                units += QuotaCost.units(.getDraft)
            } catch GmailError.notFound {
                calls += 1
                units += QuotaCost.units(.getDraft)
                continue
            }
            var draft = full
            var repairsBody = false
            if let message = full.message {
                let parts = BodyPartFetcher.requestable(message).count
                calls += parts
                units += QuotaCost.units(.getAttachment) * parts
                do {
                    draft.message = try await BodyPartFetcher.fill(message, api: api, priority: .sync, log: log,
                                                                   account: account)
                } catch let error as GmailError where !error.abortsFanOut {
                    // Why: a copy without that part would replace the local draft and could be sent as it is; the
                    // local copy stays, the listing counts as partial so the draft is not discarded, and the next
                    // incremental run refreshes drafts again
                    complete = false
                    deferred = true
                    log.notice("account \(account.rawValue): body of draft \(stub.id) deferred (\(Self.code(error)))")
                    continue
                }
                repairsBody = try storedWithoutBodyPart(stub.id, message: message)
            }
            do {
                var upsert = try GmailMapper.remoteDraft(draft)
                cache[stub.id] = upsert
                upsert.repairsDegradedBody = repairsBody
                drafts.append(upsert)
                if let message = draft.message {
                    let inHorizon = (message.internalDateValue ?? .distantPast) >= horizon
                    messages.append(try GmailMapper.messageUpsert(message, includeBody: inHorizon))
                }
            } catch {
                complete = false
                log.notice("account \(account.rawValue): draft \(stub.id) skipped (\(Self.code(error)))")
            }
        }
        if !messages.isEmpty {
            let result = try store.upsertMessages(messages, account: account, generation: generation)
            if !result.unknownLabelIDs.isEmpty { try await refreshLabels() }
        }
        // Why: a draft uploaded after the listing was read is missing from it or older there, not deleted or edited
        // elsewhere; the next refresh decides
        let listedMessages = Dictionary(listed.map { ($0.id, $0.message?.id ?? "") }, uniquingKeysWith: { first, _ in first })
        let raced = Set(try uploadedDrafts()
            .filter { uploadedBefore[$0.key] != $0.value && listedMessages[$0.key] != $0.value }.keys)
        if !raced.isEmpty {
            complete = false
            drafts.removeAll { raced.contains($0.gmailDraftID.rawValue) }
        }
        // Why: a scheduled send this refresh stopped (its Gmail copy was gone) is reported as the upload reports it,
        // so a send never stops without the user being told
        for stopped in try store.reconcileRemoteDrafts(drafts, account: account, complete: complete, listedAt: started) {
            log.notice("draft \(stopped.draft.rawValue): Gmail draft gone, its scheduled send stopped")
            emit?(.sendFailed(stopped.draft, stopped.error))
        }
        draftCache = cache
        draftsDeferred = deferred
        let finished = clock.now
        try store.updateSyncState(account: account) { $0.draftsRefreshedAt = finished }
        appendLog("drafts", started, finished, outcome: "ok",
                  units: units, requests: calls,
                  Counts(added: 0, changed: drafts.count, deleted: 0), errorCode: nil)
        log.info("account \(account.rawValue): drafts refreshed (\(listed.count) listed, \(complete ? "complete" : "partial"))")
        return drafts.count
    }

    // Why: a build that stored a draft read while one of its body parts could not be downloaded kept the copy
    // without it under the message id Gmail still has, and a refresh rewrites a draft only when that id changes. Such a
    // copy, not edited here since, is replaced with the whole one once the part has downloaded.
    private func storedWithoutBodyPart(_ gmailDraftID: String, message: GmailMessage) throws -> Bool {
        guard let payload = message.payload, BodyPartFetcher.mayHavePending(payload),
              let local = try store.draft(account: account, gmailDraftID: GmailDraftID(gmailDraftID)),
              local.gmailMessageID?.rawValue == message.id, !local.isDirty else { return false }
        return DegradedDraftBody.matches(local.content, unfilled: message)
    }

    private func uploadedDrafts() throws -> [String: String] {
        var messages: [String: String] = [:]
        for draft in try store.drafts(account: account, states: [.editing, .scheduled, .failed], limit: Int.max / 2) {
            if let id = draft.gmailDraftID?.rawValue { messages[id] = draft.gmailMessageID?.rawValue ?? "" }
        }
        return messages
    }
}
