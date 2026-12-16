import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanMIME
import OpenHumanStore

struct SendPipeline: Sendable {
    typealias Decision = OperationDrainer.Decision

    let context: DrainContext

    enum Presence { case exists(GmailDraft), gone, unknown(Error) }

    // Why: Gmail can still list a draft for a while after a send it did not answer; the next look waits this long
    static let settleDelay: TimeInterval = 120
    // A stored copy older than this is rebuilt before sending, so its Date header is the time it was sent
    static let staleDateAfter: TimeInterval = 60

    // Why: the Gmail draft already holds the bytes, so attachments are read or downloaded only when a re-upload or a
    // local copy of the sent message needs them
    final class LazyMessage {
        private let context: DrainContext
        private let draft: DraftListItem
        private let expectedID: String
        private var built: DraftMessage?

        init(context: DrainContext, draft: DraftListItem, messageID: String) {
            self.context = context
            self.draft = draft
            expectedID = messageID
        }

        var messageID: String { built?.messageID ?? expectedID }

        func get() async throws -> DraftMessage {
            if let built { return built }
            let made = try await context.message(for: draft)
            built = made
            return made
        }
    }

    // Why: a check that keeps failing must not ask Gmail every 30 s forever; the gap grows with the op's age
    static func recheckDelay(createdAt: Date, now: Date) -> TimeInterval {
        min(max(now.timeIntervalSince(createdAt) / 4, OperationDrainer.unconfirmedRetry.timeInterval), 1_800)
    }

    func run(_ op: OperationItem, draftID: DraftID, report: inout OperationDrainer.PassReport) async -> Decision {
        let now = context.clock.now
        let draft: DraftListItem
        do {
            guard let row = try context.store.draft(draftID) else {
                return .init(.fail(code: "draft_missing", message: "the draft no longer exists locally"))
            }
            draft = row
        } catch {
            return OperationDrainer.classify(error, now: now, limit: OperationDrainer.maxSendAttempts)
        }
        guard draft.state == .sending else {
            return .init(.fail(code: "draft_state", message: "the draft is \(draft.state.rawValue), not sending"))
        }
        guard let gmailDraftID = draft.gmailDraftID else {
            return .init(.fail(code: "not_uploaded", message: "the draft was never saved to Gmail"))
        }
        guard !draft.isDirty else {
            return .init(.fail(code: "draft_changed", message: "the draft changed after it was saved for sending"))
        }
        let account: AccountItem?
        do {
            account = try context.store.accounts().first { $0.id == context.account }
        } catch {
            return OperationDrainer.classify(error, now: now, limit: OperationDrainer.maxSendAttempts)
        }
        let message = LazyMessage(context: context, draft: draft,
                                  messageID: DraftMessage.messageID(for: draft, account: account))
        // The Message-IDs a sent copy can carry: ours, and the one of the draft as last synced (a draft written in
        // Gmail and never rebuilt here keeps Gmail's own)
        let synced = draft.gmailMessageID.flatMap {
            try? context.store.message(account: context.account, gmailMessageID: $0)?.rfc822MessageID
        }
        let knownMessageIDs = Self.uniqueMessageIDs([message.messageID, synced])

        // Why: Gmail's copy is looked at before every send. It may be gone, already sent by an earlier attempt whose
        // answer was lost, or changed on another device since this Mac saved it.
        let remote: GmailDraft
        switch await presence(gmailDraftID, report: &report) {
        case .gone:
            let removed = [draft.gmailMessageID].compactMap { $0 }
            if op.attempts > 0 {
                return await consumed(op, draft: draft, messageIDs: knownMessageIDs, message: message,
                                      removedDraftMessages: removed, report: &report)
            }
            return await draftVanished(op, draft: draft, messageIDs: knownMessageIDs, message: message,
                                       removedDraftMessages: removed, report: &report)
        case .unknown(let error):
            if op.attempts > 0 { return lookAgainLater(op, error) }
            return checkFailed(error, now: now)
        case .exists(let found):
            remote = found
        }
        let messageIDs = Self.uniqueMessageIDs(knownMessageIDs.map { Optional($0) }
                                               + [Self.header("Message-ID", of: remote)])
        if op.attempts > 0 {
            do {
                if let stub = try await sentCopy(of: messageIDs, report: &report) {
                    context.log.notice("draft \(draft.id.rawValue): an earlier attempt was sent as \(stub.id)")
                    return await delivered(stub, draft: draft, message: message,
                                           removedDraftMessages: [draft.gmailMessageID].compactMap { $0 },
                                           report: &report)
                }
            } catch {
                return lookAgainLater(op, error)
            }
        }
        if Self.changedElsewhere(draft, remote: remote, ownMessageID: message.messageID, attempts: op.attempts) {
            context.log.notice("draft \(draft.id.rawValue): the Gmail draft changed elsewhere; holding the send")
            return .init(.fail(code: "remote_changed", message: MailStore.remoteChangedSendError))
        }

        var wroteToGmail = false
        var rewrittenMessageID: GmailMessageID?
        do {
            let labelNames = try context.labelNames(ofMessage: draft.gmailMessageID)
            let strip = DraftMessage.needsMarkerStrip(draft, currentLabelNames: labelNames)
            let refresh = !strip && op.attempts == 0 && Self.dateIsStale(remote, now: now)
            if strip || refresh {
                var built: DraftMessage?
                do {
                    built = try await message.get()
                } catch {
                    if strip {
                        return OperationDrainer.classify(error, now: now, limit: OperationDrainer.maxSendAttempts)
                    }
                    // Gmail's copy is complete; only its Date is old, which is better than not sending
                    context.log.notice("draft \(draft.id.rawValue): not rebuilt (\(OperationDrainer.code(error)))")
                }
                if let built {
                    do {
                        rewrittenMessageID = try await prepareForSend(draft, message: built, gmailDraftID: gmailDraftID,
                                                                      wrote: &wroteToGmail, report: &report)
                    } catch let error where refresh && !wroteToGmail && Self.isLocalBuildFailure(error) {
                        context.log.notice("draft \(draft.id.rawValue): not rebuilt (\(OperationDrainer.code(error)))")
                    }
                    if let rewrittenMessageID {
                        do {
                            try context.store.recordSendRewrite(draft.id, gmailDraftID: gmailDraftID,
                                                                gmailMessageID: rewrittenMessageID)
                        } catch {
                            context.log.notice("draft \(draft.id.rawValue): rewritten message id not recorded")
                        }
                    }
                }
            }
        } catch GmailError.notFound {
            return await draftVanished(op, draft: draft, messageIDs: messageIDs, message: message,
                                       removedDraftMessages: [draft.gmailMessageID, rewrittenMessageID].compactMap { $0 },
                                       report: &report)
        } catch {
            return afterWrite(OperationDrainer.classify(error, now: now, limit: OperationDrainer.maxSendAttempts),
                              op: op, wroteToGmail: wroteToGmail)
        }

        let removedDraftMessages = [draft.gmailMessageID, rewrittenMessageID].compactMap { $0 }
        let sent: GmailMessage
        do {
            report.gmailCalls += 1
            sent = try await context.api.sendDraft(id: gmailDraftID.rawValue)
        } catch {
            return await sendFailed(error, op: op, draft: draft, message: message, messageIDs: messageIDs,
                                    gmailDraftID: gmailDraftID, wroteToGmail: wroteToGmail,
                                    removedDraftMessages: removedDraftMessages, report: &report)
        }
        context.log.notice("draft \(draft.id.rawValue): sent as message \(sent.id)")
        return await delivered(sent, draft: draft, message: message, removedDraftMessages: removedDraftMessages,
                               report: &report)
    }

    // Why: a scheduled, agent or clean draft is sent from the copy this Mac saved; if Gmail holds a different message
    // now, someone edited it elsewhere, and sending would either overwrite that edit or send text nobody here saw.
    // After an earlier attempt of this send, a new message carrying our Message-ID is that attempt's own rewrite.
    static func changedElsewhere(_ draft: DraftListItem, remote: GmailDraft, ownMessageID: String,
                                 attempts: Int) -> Bool {
        guard let stored = draft.gmailMessageID?.rawValue, let current = remote.message?.id, current != stored else {
            return false
        }
        if attempts > 0, let carried = header("Message-ID", of: remote), bare(carried) == bare(ownMessageID) {
            return false
        }
        return true
    }

    static func dateIsStale(_ remote: GmailDraft, now: Date) -> Bool {
        guard let value = header("Date", of: remote), let date = MIMEDate.parse(value) else { return true }
        return now.timeIntervalSince(date) > staleDateAfter
    }

    static func header(_ name: String, of remote: GmailDraft) -> String? {
        remote.message?.payload?.headers?.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    static func bare(_ messageID: String) -> String {
        messageID.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t\r\n"))
    }

    static func uniqueMessageIDs(_ ids: [String?]) -> [String] {
        var seen = Set<String>()
        return ids.compactMap { $0.map(bare) }.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    // A failure building or encoding our own copy, before anything reached Gmail
    static func isLocalBuildFailure(_ error: Error) -> Bool {
        guard let gmail = error as? GmailError else { return true }
        if case .payloadTooLarge = gmail { return true }
        return false
    }

    // The first look failed before anything was sent: a refusal of that read must not end the send for good
    func checkFailed(_ error: Error, now: Date) -> Decision {
        var decision = OperationDrainer.classify(error, now: now, limit: OperationDrainer.maxSendAttempts)
        if case let .fail(code, message) = decision.disposition {
            decision.disposition = .retry(code: code, message: message, at: nil,
                                          limit: OperationDrainer.maxSendAttempts)
        }
        return decision
    }

    func prepareForSend(_ draft: DraftListItem, message: DraftMessage, gmailDraftID: GmailDraftID, wrote: inout Bool,
                        report: inout OperationDrainer.PassReport) async throws -> GmailMessageID? {
        let raw = try message.raw(forSend: true)
        let updated: GmailDraft
        do {
            report.gmailCalls += 1
            updated = try await context.api.updateDraft(id: gmailDraftID.rawValue, rawRFC822: raw,
                                                        threadID: draft.gmailThreadID?.rawValue)
            wrote = true
        } catch {
            if !OperationDrainer.neverReachedGmail(error) { wrote = true }
            throw error
        }
        guard let returned = updated.message else { return nil }
        let markers = try markerIDs(on: returned.labelIds)
        guard !markers.isEmpty else { return GmailMessageID(returned.id) }
        do {
            report.gmailCalls += 1
            _ = try await context.api.modifyMessage(id: returned.id, add: [], remove: markers)
        } catch GmailError.notFound {
        } catch GmailError.badRequest {
            context.log.notice("draft \(draft.id.rawValue): marker label removal refused (treated as done)")
        }
        return GmailMessageID(returned.id)
    }

    func markerIDs(on labelIds: [String]?) throws -> [String] {
        if let labelIds {
            return try context.labels.names(of: labelIds).filter { DraftMessage.isMarkerLabel($0.key) }.map(\.value).sorted()
        }
        return try context.labels.knownIDs().filter { DraftMessage.isMarkerLabel($0.key) }.map(\.value).sorted()
    }

    private func sendFailed(_ error: Error, op: OperationItem, draft: DraftListItem, message: LazyMessage,
                            messageIDs: [String], gmailDraftID: GmailDraftID, wroteToGmail: Bool,
                            removedDraftMessages: [GmailMessageID],
                            report: inout OperationDrainer.PassReport) async -> Decision {
        let now = context.clock.now
        if OperationDrainer.neverReachedGmail(error) {
            return afterWrite(OperationDrainer.classify(error, now: now, limit: OperationDrainer.maxSendAttempts),
                              op: op, wroteToGmail: wroteToGmail)
        }
        switch error as? GmailError {
        case .notFound?:
            return await draftVanished(op, draft: draft, messageIDs: messageIDs, message: message,
                                       removedDraftMessages: removedDraftMessages, report: &report)
        case .badRequest?, .forbidden?, .payloadTooLarge?, .preconditionFailed?:
            return OperationDrainer.classify(error, now: now)
        default:
            break
        }
        // The request may have reached Gmail: never resend blindly
        let code = OperationDrainer.code(error)
        context.log.notice("draft \(draft.id.rawValue): send outcome unknown (\(code)), checking the draft")
        if Task.isCancelled {
            return .init(.retry(code: "send_interrupted", message: "the send was interrupted", at: now, limit: .max),
                         stopPass: true)
        }
        switch await presence(gmailDraftID, report: &report) {
        case .gone:
            return await consumed(op, draft: draft, messageIDs: messageIDs, message: message,
                                  removedDraftMessages: removedDraftMessages, report: &report)
        case .exists:
            // Why: Gmail may still be sending it; the next attempt waits, then looks for the sent copy before sending
            let wait = max(Self.recheckDelay(createdAt: op.createdAt, now: now), Self.settleDelay)
            return .init(.retry(code: code, message: "not confirmed: the Gmail draft is still there",
                                at: now.addingTimeInterval(wait), limit: OperationDrainer.maxSendAttempts))
        case .unknown(let checkError):
            return .init(.retry(code: "send_unconfirmed", message: "the send may have reached Gmail; checking again",
                                at: now.addingTimeInterval(Self.recheckDelay(createdAt: op.createdAt, now: now)),
                                limit: .max),
                         stopPass: OperationDrainer.classify(checkError, now: now).stopPass)
        }
    }

    func consumed(_ op: OperationItem, draft: DraftListItem, messageIDs: [String], message: LazyMessage,
                  removedDraftMessages: [GmailMessageID], report: inout OperationDrainer.PassReport) async -> Decision {
        do {
            if let stub = try await sentCopy(of: messageIDs, report: &report) {
                context.log.notice("draft \(draft.id.rawValue): found the sent copy \(stub.id) after an unclear send")
                return await delivered(stub, draft: draft, message: message, removedDraftMessages: removedDraftMessages,
                                       report: &report)
            }
        } catch {
            return lookAgainLater(op, error)
        }
        if op.attempts + 1 < OperationDrainer.maxSendAttempts {
            let now = context.clock.now
            return .init(.retry(code: "sent_unconfirmed", message: "the draft is gone; looking for the sent copy",
                                at: now.addingTimeInterval(Self.recheckDelay(createdAt: op.createdAt, now: now)),
                                limit: .max))
        }
        context.log.notice("draft \(draft.id.rawValue): sent copy not found; taking the consumed draft as sent")
        return .init(.cancel(code: "target_gone", message: "sent; the sent copy arrives with the next sync"),
                     event: .sent(draft.id, nil))
    }

    func draftVanished(_ op: OperationItem, draft: DraftListItem, messageIDs: [String], message: LazyMessage,
                       removedDraftMessages: [GmailMessageID], report: inout OperationDrainer.PassReport) async -> Decision {
        if op.attempts > 0 {
            return await consumed(op, draft: draft, messageIDs: messageIDs, message: message,
                                  removedDraftMessages: removedDraftMessages, report: &report)
        }
        if op.origin != .scheduler, let stub = try? await sentCopy(of: messageIDs, report: &report) {
            context.log.notice("draft \(draft.id.rawValue): sent elsewhere before our send; found the sent copy \(stub.id)")
            return await delivered(stub, draft: draft, message: message, removedDraftMessages: removedDraftMessages,
                                   report: &report)
        }
        return draftGone(op, draft: draft)
    }

    // Looks in SENT for each Message-ID the message may have gone out with: ours, and the one Gmail's draft carried
    func sentCopy(of messageIDs: [String], report: inout OperationDrainer.PassReport) async throws -> GmailMessage? {
        for id in Self.uniqueMessageIDs(messageIDs) {
            report.gmailCalls += 1
            let found = try await context.api.listMessages(ListQuery(labelIDs: ["SENT"], q: "rfc822msgid:\(id)", maxResults: 5),
                                                           priority: .queue)
            if let first = found.messages?.first { return first }
        }
        return nil
    }

    func draftGone(_ op: OperationItem, draft: DraftListItem) -> Decision {
        if op.origin == .scheduler {
            return .init(.cancel(code: "target_gone", message: "the Gmail draft was sent or deleted elsewhere"))
        }
        if let gmailDraftID = draft.gmailDraftID {
            do {
                try context.store.detachGoneGmailDraft(draft.id, gmailDraftID: gmailDraftID)
            } catch {
                context.log.notice("draft \(draft.id.rawValue): the gone Gmail draft was not detached")
            }
        }
        return .init(.fail(code: "draft_gone", message: MailStore.gmailDraftGoneSendError))
    }

    private func delivered(_ sent: GmailMessage, draft: DraftListItem, message: LazyMessage,
                           removedDraftMessages: [GmailMessageID],
                           report: inout OperationDrainer.PassReport) async -> Decision {
        var stub = sent
        do {
            let markers = try markerIDs(on: sent.labelIds ?? [])
            if !markers.isEmpty {
                report.gmailCalls += 1
                let cleaned = try await context.api.modifyMessage(id: sent.id, add: [], remove: markers)
                stub.labelIds = cleaned.labelIds ?? sent.labelIds?.filter { !markers.contains($0) }
            }
        } catch {
            context.log.notice("draft \(draft.id.rawValue): marker labels left on the sent copy (\(OperationDrainer.code(error)))")
        }
        let upsert = await sentUpsert(stub, draft: draft, message: message, report: &report)
        let echo = draft.gmailDraftID.map {
            OperationDrainer.DraftEcho.deleted(gmailDraftID: $0, gmailMessageIDs: removedDraftMessages)
        }
        return .init(.complete(.sent(upsert)), event: .sent(draft.id, GmailMessageID(sent.id)), draftEcho: echo)
    }

    func sentUpsert(_ stub: GmailMessage, draft: DraftListItem, message: LazyMessage,
                    report: inout OperationDrainer.PassReport) async -> MessageUpsert {
        do {
            report.gmailCalls += 1
            let full = try await context.api.getMessage(id: stub.id, format: .full, metadataHeaders: [], priority: .queue)
            return try GmailMapper.messageUpsert(full, includeBody: true)
        } catch {
            context.log.notice("draft \(draft.id.rawValue): sent copy not read (\(OperationDrainer.code(error))); using our own")
        }
        let built = try? await message.get()
        let raw = built.flatMap { try? $0.raw(forSend: true) } ?? Data()
        var upsert = MessageUpsert(
            gmailMessageID: GmailMessageID(stub.id),
            gmailThreadID: GmailThreadID(stub.threadId ?? draft.gmailThreadID?.rawValue ?? stub.id),
            historyID: stub.historyIDValue ?? HistoryID(0), internalDate: stub.internalDateValue ?? context.clock.now,
            labelIDs: (stub.labelIds ?? ["SENT"]).map { GmailLabelID($0) }, snippet: stub.snippet ?? "",
            sizeEstimate: stub.sizeEstimate ?? raw.count)
        if let parsed = try? MIMEParser.parse(rfc822: raw) {
            let (body, _) = GmailMapper.bodyUpsert(parsed)
            upsert.headers = GmailMapper.headers(parsed)
            upsert.body = body
            if upsert.snippet.isEmpty { upsert.snippet = String(body.searchText.prefix(100)) }
        }
        return upsert
    }

    func presence(_ id: GmailDraftID, report: inout OperationDrainer.PassReport) async -> Presence {
        do {
            report.gmailCalls += 1
            return .exists(try await context.api.getDraft(id: id.rawValue, format: .metadata))
        } catch GmailError.notFound {
            return .gone
        } catch {
            return .unknown(error)
        }
    }

    // Fate of the earlier attempt is unknown and the check failed: release, never end the op or count a failure
    func lookAgainLater(_ op: OperationItem, _ error: Error) -> Decision {
        let now = context.clock.now
        var decision = OperationDrainer.classify(error, now: now, limit: .max)
        switch decision.disposition {
        case .fail, .retry, .complete, .cancel:
            decision.disposition = .release(at: now.addingTimeInterval(Self.recheckDelay(createdAt: op.createdAt, now: now)))
        case .release:
            break
        }
        return decision
    }

    func afterWrite(_ decision: Decision, op: OperationItem, wroteToGmail: Bool) -> Decision {
        guard wroteToGmail, op.origin == .scheduler, case let .release(at) = decision.disposition else { return decision }
        var adjusted = decision
        adjusted.disposition = .retry(code: "released_after_strip", message: "markers already removed; sending later",
                                      at: at, limit: .max)
        return adjusted
    }
}
