import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanMIME
import OpenHumanStore

struct SendPipeline: Sendable {
    typealias Decision = OperationDrainer.Decision

    let context: DrainContext

    enum Presence { case exists(GmailDraft), gone, unknown(Error) }
    // `elsewhere`: a message that may be this draft sent from another Gmail client, or nil when there is no thread to
    // look in; the send is held for the user to confirm
    enum SentCheck { case sent(GmailMessage), notFound, unknown(Error), elsewhere(GmailMessage?) }

    // What a sent copy of this draft can be found by
    struct Known {
        // Message-ID headers it may carry: ours, and those of the draft as synced, as Gmail holds it, or as it was
        var messageIDs: [String]
        // Gmail message ids the draft had; a sent draft can keep its message id
        var gmailMessageIDs: [String]
        var threadID: GmailThreadID?
    }

    // Why: Gmail can still list a draft for a while after a send it did not answer; the next look waits this long.
    // It only orders looks after a drafts.send that has returned. A send another process may still be running is
    // never requeued while it can be in flight (MailStore.sendCallLease outlasts GmailClient.sendDraftDurationLimit).
    static let settleMargin: TimeInterval = 60
    static let settleDelay: TimeInterval = GmailClient.sendDraftTimeout.timeInterval + settleMargin
    // A stored copy older than this is rebuilt before sending, so its Date header is the time it was sent
    static let staleDateAfter: TimeInterval = 60
    // Why: by then Gmail's search and reads are current. A send none of whose tries Gmail answered, and that still has
    // no sent copy, fails for the user to check instead of staying "sending" for good.
    static let unconfirmedGiveUpAfter: TimeInterval = 86_400

    // Why: the Gmail draft already holds the bytes, so attachments are read or downloaded only when a re-upload or a
    // local copy of the sent message needs them
    final class LazyMessage {
        private let context: DrainContext
        private let draft: DraftListItem
        private let expectedID: String
        private var built: DrainContext.DraftBuild?

        init(context: DrainContext, draft: DraftListItem, messageID: String) {
            self.context = context
            self.draft = draft
            expectedID = messageID
        }

        var messageID: String { built?.message.messageID ?? expectedID }

        func get() async throws -> DraftMessage { try await build().message }

        func build() async throws -> DrainContext.DraftBuild {
            if let built { return built }
            let made = try await context.build(draft)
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
        let progress: SendProgress
        do {
            guard let row = try context.store.draft(draftID) else {
                return .init(.fail(code: "draft_missing", message: "the draft no longer exists locally"))
            }
            draft = row
            progress = try context.store.sendProgress(op.id)
        } catch {
            return OperationDrainer.classify(error, now: now, limit: OperationDrainer.maxSendAttempts)
        }
        guard draft.state == .sending else {
            return .init(.fail(code: "draft_state", message: "the draft is \(draft.state.rawValue), not sending"))
        }
        let account: AccountItem?
        do {
            account = try context.store.accounts().first { $0.id == context.account }
        } catch {
            return OperationDrainer.classify(error, now: now, limit: OperationDrainer.maxSendAttempts)
        }
        let message = LazyMessage(context: context, draft: draft,
                                  messageID: DraftMessage.messageID(for: draft, account: account))
        if let sentID = progress.sentMessageID {
            // Gmail answered with the sent copy; only recording it here failed
            let removed = Self.unique([draft.gmailMessageID?.rawValue] + progress.wroteMessageIDs.map { Optional($0) })
            return await delivered(op, GmailMessage(id: sentID, threadId: draft.gmailThreadID?.rawValue), draft: draft,
                                   message: message, removedDraftMessages: removed.map { GmailMessageID($0) },
                                   report: &report)
        }
        if let earlier = progress.priorSentMessageID {
            // Gmail confirmed an earlier send of this draft that was not recorded here: it is never sent again
            return await alreadySent(op, GmailMessage(id: earlier, threadId: draft.gmailThreadID?.rawValue), draft: draft,
                                     progress: progress, message: message,
                                     removedDraftMessages: [draft.gmailMessageID].compactMap { $0 }, report: &report)
        }
        // Why: a drafts.send that may have reached Gmail is not followed by another look or send until Gmail has had
        // time to finish it and list the sent copy, whether it timed out, was interrupted, or its app quit mid-send
        if let issued = progress.issuedAt, now < issued.addingTimeInterval(Self.settleDelay) {
            return .init(.release(at: issued.addingTimeInterval(Self.settleDelay)))
        }
        let sendIssued = progress.issuedAt != nil
        guard let gmailDraftID = draft.gmailDraftID else {
            return .init(.fail(code: "not_uploaded", message: "the draft was never saved to Gmail"))
        }
        guard !draft.isDirty else {
            return .init(.fail(code: "draft_changed", message: "the draft changed after it was saved for sending"))
        }
        let synced = draft.gmailMessageID.flatMap {
            try? context.store.message(account: context.account, gmailMessageID: $0)?.rfc822MessageID
        }
        var known = Known(
            messageIDs: Self.uniqueMessageIDs([message.messageID, synced] + progress.priorMessageIDs.map { Optional($0) }),
            gmailMessageIDs: Self.unique([draft.gmailMessageID?.rawValue]
                                         + (progress.wroteMessageIDs + progress.priorGmailMessageIDs).map { Optional($0) }),
            threadID: draft.gmailThreadID)

        // Why: a Gmail draft that was gone may have been sent from another Gmail client, which gives the copy new ids.
        // Before this send's own first drafts.send, that copy is looked for by thread, subject and recipients
        let elsewhere: SentElsewhere? = progress.looksForSentElsewhere && !sendIssued
            ? SentElsewhere(draft: draft, progress: progress) : nil

        // Why: Gmail's copy is looked at before every send. It may be gone, already sent by an earlier attempt whose
        // answer was lost, or changed on another device since this Mac saved it. A local copy that may lack a body
        // part reads Gmail's whole copy, at no extra request, to tell (see `DegradedDraftBody`)
        let remote: GmailDraft
        let format: MessageFormat = DegradedDraftBody.mayBe(draft.content) ? .full : .metadata
        switch await presence(gmailDraftID, format: format, report: &report) {
        case .gone:
            let removed = [draft.gmailMessageID].compactMap { $0 }
            if sendIssued {
                return await consumed(op, draft: draft, known: known, issuedAt: progress.issuedAt, message: message,
                                      removedDraftMessages: removed, report: &report)
            }
            return await draftVanished(op, draft: draft, gmailDraftID: gmailDraftID, progress: progress, known: known,
                                       message: message, removedDraftMessages: removed, elsewhere: elsewhere,
                                       report: &report)
        case .unknown(let error):
            if sendIssued { return lookAgainLater(op, error, issuedAt: progress.issuedAt) }
            // Nothing was sent: a refusal of this read fails the send where the user sees it
            return OperationDrainer.classify(error, now: now, limit: OperationDrainer.maxSendAttempts)
        case .exists(let found):
            remote = found
            // Why: a check still to come keeps the time the gone draft was last seen, not the copy created again.
            // `now` was taken by this Mac's clock before the draft was read, so it gets the local-clock allowance;
            // Gmail's date on the draft's message needs none. A time recorded in the last minute is not written again
            let seen = [MailStore.seenByLocalClock(now), found.message?.internalDateValue].compactMap { $0 }.max()
            if elsewhere == nil, let seen, progress.draftSeenAt.map({ seen.timeIntervalSince($0) >= 60 }) ?? true {
                noteDraftSeen(op, at: seen, draft: draft)
            }
        }
        known.messageIDs = Self.uniqueMessageIDs(known.messageIDs.map { Optional($0) } + [Self.header("Message-ID", of: remote)])
        known.gmailMessageIDs = Self.unique(known.gmailMessageIDs.map { Optional($0) } + [remote.message?.id])
        if known.threadID == nil, let thread = remote.message?.threadId { known.threadID = GmailThreadID(thread) }

        // Why: before every drafts.send, also the first of a new send: "Send again" after a send that gave up, or a
        // send from another device, may already have delivered this draft. The Gmail draft is still there, so this
        // send's own drafts.send has not taken it: a copy found now is checked as an earlier send's, also after this
        // send issued one.
        switch await findSent(known, elsewhere: elsewhere, report: &report) {
        case .sent(let stub):
            context.log.notice("draft \(draft.id.rawValue): already sent as \(stub.id)")
            return await alreadySent(op, stub, draft: draft, progress: progress, message: message,
                                     removedDraftMessages: [draft.gmailMessageID].compactMap { $0 }, report: &report)
        case .elsewhere(let copy):
            return sentElsewhere(op, draft: draft, known: known, copy: copy)
        case .unknown(let error):
            if sendIssued { return lookAgainLater(op, error, issuedAt: progress.issuedAt) }
            return OperationDrainer.classify(error, now: now, limit: OperationDrainer.maxSendAttempts)
        case .notFound:
            break
        }
        // Why: Gmail answered none of these sends, so any of them may still turn up; no further one is tried
        if progress.sends >= OperationDrainer.maxSendAttempts {
            if let issued = progress.issuedAt, now.timeIntervalSince(issued) >= Self.unconfirmedGiveUpAfter {
                context.log.notice("draft \(draft.id.rawValue): no sent copy a day after the last unconfirmed send")
                return .init(.fail(code: "send_unconfirmed", message: MailStore.unconfirmedSendError))
            }
            return .init(.release(at: now.addingTimeInterval(Self.recheckDelay(createdAt: op.createdAt, now: now))))
        }
        if Self.changedElsewhere(draft, remote: remote, ownMessageID: message.messageID, progress: progress) {
            context.log.notice("draft \(draft.id.rawValue): the Gmail draft changed elsewhere; holding the send")
            return .init(.fail(code: "remote_changed", message: MailStore.remoteChangedSendError))
        }
        if let stored = draft.gmailMessageID?.rawValue, let current = remote.message?.id, current != stored,
           !progress.wroteMessageIDs.contains(current) {
            // A version this send uploaded whose answer was lost
            recordOwnVersion(GmailMessageID(current), op: op, draft: draft, gmailDraftID: gmailDraftID)
        }

        var wroteToGmail = false
        var rewrittenMessageID: GmailMessageID?
        do {
            let labelNames = try context.labelNames(ofMessage: draft.gmailMessageID)
            let strip = DraftMessage.needsMarkerStrip(draft, currentLabelNames: labelNames)
            // Why: only a draft this app wrote is rebuilt for its Date; a draft written elsewhere keeps its own headers
            // and HTML, and is sent as Gmail holds it
            let ours = Self.header("Message-ID", of: remote).map { Self.bare($0) == Self.bare(message.messageID) } ?? false
            let refresh = !strip && !sendIssued && ours && Self.dateIsStale(remote, now: now)
            // Why: a copy read here while a body part Gmail sent by attachment ID could not be downloaded lacks that
            // part; rebuilt from it, the send would replace Gmail's complete copy and send the empty or plain body.
            // The send is held until a refresh has read the whole copy and the user has seen it
            if strip, !ours, let current = remote.message,
               DegradedDraftBody.matches(draft.content, unfilled: current) {
                context.log.notice("draft \(draft.id.rawValue): the local copy lacks a body part; holding the send")
                return .init(.fail(code: "remote_changed", message: MailStore.remoteChangedSendError))
            }
            if strip || refresh {
                var build: DrainContext.DraftBuild?
                do {
                    build = try await message.build()
                } catch {
                    if strip {
                        return OperationDrainer.classify(error, now: now, limit: OperationDrainer.maxSendAttempts)
                    }
                    // Gmail's copy is complete; only its Date is old, which is better than not sending
                    context.log.notice("draft \(draft.id.rawValue): not rebuilt (\(OperationDrainer.code(error)))")
                }
                if let build {
                    if let held = try await heldBeforeUpload(build, draft: draft, remote: remote,
                                                             gmailDraftID: gmailDraftID, progress: progress,
                                                             report: &report) {
                        return held
                    }
                    do {
                        rewrittenMessageID = try await prepareForSend(draft, message: build.message, op: op,
                                                                      gmailDraftID: gmailDraftID, wrote: &wroteToGmail,
                                                                      report: &report)
                    } catch let error where refresh && !wroteToGmail && !Self.isNotFound(error) {
                        // Nothing was written: Gmail's complete copy is sent as it is
                        context.log.notice("draft \(draft.id.rawValue): not rebuilt (\(OperationDrainer.code(error)))")
                    }
                    if let rewrittenMessageID {
                        recordOwnVersion(rewrittenMessageID, op: op, draft: draft, gmailDraftID: gmailDraftID)
                    }
                }
            }
        } catch GmailError.notFound {
            let removed = [draft.gmailMessageID, rewrittenMessageID].compactMap { $0 }
            if sendIssued {
                return await consumed(op, draft: draft, known: known, issuedAt: progress.issuedAt, message: message,
                                      removedDraftMessages: removed, report: &report)
            }
            return await draftVanished(op, draft: draft, gmailDraftID: gmailDraftID, progress: progress, known: known,
                                       message: message, removedDraftMessages: removed, elsewhere: elsewhere,
                                       report: &report)
        } catch {
            return afterWrite(OperationDrainer.classify(error, now: now, limit: OperationDrainer.maxSendAttempts),
                              op: op, wroteToGmail: wroteToGmail)
        }
        if let rewrittenMessageID {
            known.gmailMessageIDs = Self.unique(known.gmailMessageIDs.map { Optional($0) } + [rewrittenMessageID.rawValue])
        }

        let removedDraftMessages = [draft.gmailMessageID, rewrittenMessageID].compactMap { $0 }
        // Recorded before the send, so a retry, a relaunch or a requeue after a crash waits and looks first. The ids
        // its copy may carry are kept too: a later send of this draft, after an edit, looks for them before sending.
        do {
            let issuedAt = context.clock.now
            try context.store.updateSendProgress(op.id) {
                $0.issuedAt = issuedAt
                $0.sends += 1
                $0.priorMessageIDs = Self.uniqueMessageIDs(($0.priorMessageIDs + known.messageIDs).map { Optional($0) })
                $0.priorGmailMessageIDs = Self.unique(($0.priorGmailMessageIDs + known.gmailMessageIDs).map { Optional($0) })
            }
        } catch {
            return OperationDrainer.classify(error, now: now, limit: OperationDrainer.maxSendAttempts)
        }
        let sent: GmailMessage
        do {
            report.gmailCalls += 1
            sent = try await context.api.sendDraft(id: gmailDraftID.rawValue)
        } catch {
            return await sendFailed(error, op: op, draft: draft, message: message, known: known, before: progress,
                                    gmailDraftID: gmailDraftID, wroteToGmail: wroteToGmail,
                                    removedDraftMessages: removedDraftMessages, elsewhere: elsewhere, report: &report)
        }
        context.log.notice("draft \(draft.id.rawValue): sent as message \(sent.id)")
        return await delivered(op, sent, draft: draft, message: message, removedDraftMessages: removedDraftMessages,
                               report: &report)
    }

    // Why: a scheduled, agent or clean draft is sent from the copy this Mac saved; if Gmail holds a different message
    // now, someone edited it elsewhere, and sending would either overwrite that edit or send text nobody here saw.
    // Only a version this send wrote itself is exempt: one whose id it recorded, or, when the answer to its upload was
    // lost, one carrying its Message-ID and the Date it recorded before uploading.
    static func changedElsewhere(_ draft: DraftListItem, remote: GmailDraft, ownMessageID: String,
                                 progress: SendProgress) -> Bool {
        guard let stored = draft.gmailMessageID?.rawValue, let current = remote.message?.id, current != stored else {
            return false
        }
        if progress.wroteMessageIDs.contains(current) { return false }
        guard let carried = header("Message-ID", of: remote), bare(carried) == bare(ownMessageID),
              let date = header("Date", of: remote).flatMap(MIMEDate.parse) else { return true }
        return !progress.wroteDates.contains(wholeSeconds(date))
    }

    static func wholeSeconds(_ date: Date) -> Int64 { Int64(date.timeIntervalSince1970.rounded(.down)) }

    static func dateIsStale(_ remote: GmailDraft, now: Date) -> Bool {
        guard let value = header("Date", of: remote), let date = MIMEDate.parse(value) else { return true }
        return now.timeIntervalSince(date) > staleDateAfter
    }

    static func header(_ name: String, of remote: GmailDraft) -> String? {
        remote.message.flatMap { header(name, of: $0) }
    }

    static func header(_ name: String, of message: GmailMessage) -> String? {
        message.payload?.headers?.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    static func bare(_ messageID: String) -> String {
        messageID.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t\r\n"))
    }

    static func uniqueMessageIDs(_ ids: [String?]) -> [String] {
        var seen = Set<String>()
        return ids.compactMap { $0.map(bare) }.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    static func unique(_ ids: [String?]) -> [String] {
        var seen = Set<String>()
        return ids.compactMap { $0 }.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    static func isNotFound(_ error: Error) -> Bool {
        if case .notFound? = error as? GmailError { return true }
        return false
    }

    // A failed write that Gmail refused or never received changed nothing there
    static func mayHaveWritten(_ error: Error) -> Bool {
        if OperationDrainer.neverReachedGmail(error) { return false }
        switch error as? GmailError {
        case .badRequest?, .forbidden?, .payloadTooLarge?, .preconditionFailed?, .notFound?:
            return false
        default:
            return true
        }
    }

    // Why: the rebuild can take a while (attachments are read or downloaded). If Gmail's copy changed since it was
    // checked, uploading would overwrite that edit, so the send is held instead.
    private func heldBeforeUpload(_ build: DrainContext.DraftBuild, draft: DraftListItem, remote: GmailDraft,
                                  gmailDraftID: GmailDraftID, progress: SendProgress,
                                  report: inout OperationDrainer.PassReport) async throws -> Decision? {
        let checked = remote.message?.id
        let own = Set([checked, draft.gmailMessageID?.rawValue].compactMap { $0 } + progress.wroteMessageIDs)
        var current = checked
        if let source = build.remoteSource, !own.contains(source) {
            current = source
        } else {
            report.gmailCalls += 1
            current = try await context.api.getDraft(id: gmailDraftID.rawValue, format: .minimal).message?.id
        }
        guard current != checked else { return nil }
        context.log.notice("draft \(draft.id.rawValue): the Gmail draft changed while the send rebuilt it; holding the send")
        return .init(.fail(code: "remote_changed", message: MailStore.remoteChangedSendError))
    }

    private func recordOwnVersion(_ id: GmailMessageID, op: OperationItem, draft: DraftListItem,
                                  gmailDraftID: GmailDraftID) {
        do {
            try context.store.updateSendProgress(op.id) {
                if !$0.wroteMessageIDs.contains(id.rawValue) { $0.wroteMessageIDs.append(id.rawValue) }
            }
            try context.store.recordSendRewrite(draft.id, gmailDraftID: gmailDraftID, gmailMessageID: id)
        } catch {
            context.log.notice("draft \(draft.id.rawValue): rewritten message id not recorded")
        }
    }

    func prepareForSend(_ draft: DraftListItem, message: DraftMessage, op: OperationItem, gmailDraftID: GmailDraftID,
                        wrote: inout Bool, report: inout OperationDrainer.PassReport) async throws -> GmailMessageID? {
        let raw = try message.raw(forSend: true)
        let date = Self.wholeSeconds(message.outgoing.date)
        try context.store.updateSendProgress(op.id) { if !$0.wroteDates.contains(date) { $0.wroteDates.append(date) } }
        let updated: GmailDraft
        do {
            report.gmailCalls += 1
            updated = try await context.api.updateDraft(id: gmailDraftID.rawValue, rawRFC822: raw,
                                                        threadID: draft.gmailThreadID?.rawValue)
            wrote = true
        } catch {
            if Self.mayHaveWritten(error) { wrote = true }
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

    // `before` is the progress as it was before this send was recorded
    private func sendFailed(_ error: Error, op: OperationItem, draft: DraftListItem, message: LazyMessage,
                            known: Known, before: SendProgress, gmailDraftID: GmailDraftID, wroteToGmail: Bool,
                            removedDraftMessages: [GmailMessageID], elsewhere: SentElsewhere?,
                            report: inout OperationDrainer.PassReport) async -> Decision {
        let now = context.clock.now
        if !Self.mayHaveWritten(error) {
            // Gmail never received this send or refused it: only an earlier one may have gone out
            do {
                try context.store.updateSendProgress(op.id) {
                    $0.issuedAt = before.issuedAt
                    $0.sends = before.sends
                }
            } catch {
                context.log.notice("draft \(draft.id.rawValue): the refused send was not taken back")
            }
        }
        if OperationDrainer.neverReachedGmail(error) {
            return afterWrite(OperationDrainer.classify(error, now: now, limit: OperationDrainer.maxSendAttempts),
                              op: op, wroteToGmail: wroteToGmail)
        }
        switch error as? GmailError {
        case .notFound?:
            if before.issuedAt != nil {
                return await consumed(op, draft: draft, known: known, issuedAt: before.issuedAt, message: message,
                                      removedDraftMessages: removedDraftMessages, report: &report)
            }
            return await draftVanished(op, draft: draft, gmailDraftID: gmailDraftID, progress: before, known: known,
                                       message: message, removedDraftMessages: removedDraftMessages,
                                       elsewhere: elsewhere, report: &report)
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
            return await consumed(op, draft: draft, known: known, issuedAt: now, message: message,
                                  removedDraftMessages: removedDraftMessages, report: &report)
        case .exists:
            // Why: Gmail may still be sending it; the next attempt waits, then looks for the sent copy before sending.
            // The number of sends is bounded by the send's own count, so an unknown outcome never fails it here.
            let wait = max(Self.recheckDelay(createdAt: op.createdAt, now: now), Self.settleDelay)
            return .init(.retry(code: code, message: "not confirmed: the Gmail draft is still there",
                                at: now.addingTimeInterval(wait), limit: .max))
        case .unknown(let checkError):
            return .init(.retry(code: "send_unconfirmed", message: "the send may have reached Gmail; checking again",
                                at: now.addingTimeInterval(Self.recheckDelay(createdAt: op.createdAt, now: now)),
                                limit: .max),
                         stopPass: OperationDrainer.classify(checkError, now: now).stopPass)
        }
    }

    // The Gmail draft is gone after this send was issued: it was most likely sent. `issuedAt` is the latest send.
    func consumed(_ op: OperationItem, draft: DraftListItem, known: Known, issuedAt: Date?, message: LazyMessage,
                  removedDraftMessages: [GmailMessageID], report: inout OperationDrainer.PassReport) async -> Decision {
        switch await findSent(known, report: &report) {
        case .sent(let stub):
            context.log.notice("draft \(draft.id.rawValue): found the sent copy \(stub.id) after an unclear send")
            return await delivered(op, stub, draft: draft, message: message, removedDraftMessages: removedDraftMessages,
                                   report: &report)
        case .unknown(let error):
            return lookAgainLater(op, error, issuedAt: issuedAt)
        case .notFound, .elsewhere:
            // Not asked for here: this send's own drafts.send may have reached Gmail
            break
        }
        // Why: only looks that came back empty count; the op's attempts also count sends that timed out
        let looks: Int
        do {
            looks = try context.store.updateSendProgress(op.id) { $0.emptyLooks += 1 }.emptyLooks
        } catch {
            return lookAgainLater(op, error, issuedAt: issuedAt)
        }
        if looks < OperationDrainer.maxSendAttempts {
            let now = context.clock.now
            return .init(.retry(code: "sent_unconfirmed", message: "the draft is gone; looking for the sent copy",
                                at: now.addingTimeInterval(Self.recheckDelay(createdAt: op.createdAt, now: now)),
                                limit: .max))
        }
        // Why: it may not have gone out. The text stays here with the Gmail ids, for the user to check Sent; "Send
        // again" looks for the copy once more before it creates the Gmail draft again.
        context.log.notice("draft \(draft.id.rawValue): the Gmail draft is gone and no sent copy turned up")
        return draftGone(op, draft: draft, known: known, code: "sent_copy_missing",
                         message: MailStore.sentCopyMissingSendError)
    }

    // A sent copy turned up while this send's own drafts.send cannot have taken the Gmail draft. The copy may come
    // from an earlier send of this draft; when the user changed the draft since, their changes were never sent. They
    // are kept here, with a failure that says so, instead of being dropped by marking the draft sent. Nothing is sent:
    // the copy carries this draft's Message-ID, so a second message would go out with the same one.
    private func alreadySent(_ op: OperationItem, _ stub: GmailMessage, draft: DraftListItem, progress: SendProgress,
                             message: LazyMessage, removedDraftMessages: [GmailMessageID],
                             report: inout OperationDrainer.PassReport) async -> Decision {
        if progress.earlierVersionMayHaveGone,
           !Self.isCurrentVersion(stub, draft: draft, progress: progress) {
            context.log.notice("draft \(draft.id.rawValue): an earlier version went out as \(stub.id); keeping the edits")
            // Why: after a drafts.send of its own whose answer was lost, the copy found may be this send's, under an
            // id Gmail gave it; the user is not told the changes were not sent, or they might send them twice
            let text = progress.issuedAt == nil ? MailStore.earlierVersionSentError
                : MailStore.thisOrEarlierVersionSentError
            return .init(.fail(code: "earlier_version_sent", message: text))
        }
        return await delivered(op, stub, draft: draft, message: message, removedDraftMessages: removedDraftMessages,
                               report: &report)
    }

    // The copy is the draft as it is now: its Gmail message, or a version this send wrote, went out
    static func isCurrentVersion(_ stub: GmailMessage, draft: DraftListItem, progress: SendProgress) -> Bool {
        stub.id == draft.gmailMessageID?.rawValue || progress.wroteMessageIDs.contains(stub.id)
    }

    // The Gmail draft is gone and this send has not issued a drafts.send
    func draftVanished(_ op: OperationItem, draft: DraftListItem, gmailDraftID: GmailDraftID, progress: SendProgress,
                       known: Known, message: LazyMessage, removedDraftMessages: [GmailMessageID],
                       elsewhere: SentElsewhere? = nil, report: inout OperationDrainer.PassReport) async -> Decision {
        if op.origin == .scheduler {
            return .init(.cancel(code: "target_gone", message: "the Gmail draft was sent or deleted elsewhere"))
        }
        let now = context.clock.now
        switch await findSent(known, elsewhere: elsewhere, report: &report) {
        case .sent(let stub):
            context.log.notice("draft \(draft.id.rawValue): sent elsewhere before our send; found the sent copy \(stub.id)")
            return await alreadySent(op, stub, draft: draft, progress: progress, message: message,
                                     removedDraftMessages: removedDraftMessages, report: &report)
        case .elsewhere(let copy):
            return sentElsewhere(op, draft: draft, known: known, copy: copy)
        case .unknown(let error):
            // Why: a look that failed is not "not sent"; the send looks again, and after its tries fails as gone
            let code = OperationDrainer.code(error)
            context.log.notice("draft \(draft.id.rawValue): Gmail draft gone, sent copy not looked up (\(code))")
            let classified = OperationDrainer.classify(error, now: now, limit: OperationDrainer.maxSendAttempts)
            if case .release = classified.disposition { return classified }
            if op.attempts + 1 < OperationDrainer.maxSendAttempts {
                return .init(.retry(code: "sent_check_failed", message: "the Gmail draft is gone; looking for a sent copy",
                                    at: now.addingTimeInterval(Self.recheckDelay(createdAt: op.createdAt, now: now)),
                                    limit: OperationDrainer.maxSendAttempts))
            }
            return draftGone(op, draft: draft, known: known)
        case .notFound:
            if progress.recreateGoneDraft {
                return await recreate(op, draft: draft, replacing: gmailDraftID, message: message, report: &report)
            }
            return draftGone(op, draft: draft, known: known)
        }
    }

    // Why: the user's text stays here with the dead Gmail ids, which "Send again" uses to look for a sent copy once
    // more before it creates the Gmail draft again; the drafts sweep keeps such a draft
    func draftGone(_ op: OperationItem, draft: DraftListItem, known: Known, code: String = "draft_gone",
                   message: String = MailStore.gmailDraftGoneSendError) -> Decision {
        do {
            try context.store.updateSendProgress(op.id) {
                $0.priorMessageIDs = known.messageIDs
                $0.priorGmailMessageIDs = known.gmailMessageIDs
            }
        } catch {
            context.log.notice("draft \(draft.id.rawValue): the gone draft's ids were not kept with the send")
        }
        return .init(.fail(code: code, message: message))
    }

    // Why: the copy found may be this draft, sent from Gmail's own client under new ids, or the thread could not be
    // looked in. Nothing is sent; the text and the Gmail ids stay, and sending again after this sends it
    func sentElsewhere(_ op: OperationItem, draft: DraftListItem, known: Known, copy: GmailMessage?) -> Decision {
        if let copy {
            context.log.notice("draft \(draft.id.rawValue): \(copy.id) in its thread has its subject and recipients; asking first")
        } else {
            context.log.notice("draft \(draft.id.rawValue): no thread to look in for a copy sent elsewhere; asking first")
        }
        return draftGone(op, draft: draft, known: known, code: "sent_elsewhere",
                         message: MailStore.mayHaveBeenSentElsewhereError)
    }

    private func noteDraftSeen(_ op: OperationItem, at date: Date, draft: DraftListItem) {
        do {
            try context.store.updateSendProgress(op.id) { $0.noteDraftSeen(at: date) }
        } catch {
            context.log.notice("draft \(draft.id.rawValue): the time its Gmail draft was seen was not kept")
        }
    }

    // "Send again" after the Gmail draft was gone, and no sent copy turned up: the draft is created in Gmail again
    // from the text kept here, and sent on the next pass
    func recreate(_ op: OperationItem, draft: DraftListItem, replacing old: GmailDraftID, message: LazyMessage,
                  report: inout OperationDrainer.PassReport) async -> Decision {
        let now = context.clock.now
        do {
            let built = try await message.get()
            let raw = try built.raw(forSend: true)
            let date = Self.wholeSeconds(built.outgoing.date)
            try context.store.updateSendProgress(op.id) { if !$0.wroteDates.contains(date) { $0.wroteDates.append(date) } }
            let thread = draft.gmailThreadID?.rawValue
            let saved: GmailDraft
            // Why: an earlier try may have created it and lost the answer; that draft is used, not a second one
            if let orphan = try await DraftUpload(context: context).findOrphan(messageID: built.messageID, report: &report) {
                report.gmailCalls += 1
                saved = try await context.api.updateDraft(id: orphan, rawRFC822: raw, threadID: thread)
            } else {
                report.gmailCalls += 1
                saved = try await context.api.createDraft(rawRFC822: raw, threadID: thread)
            }
            guard let returned = saved.message else { throw GmailError.decoding("drafts: message missing") }
            try context.store.attachRecreatedGmailDraft(draft.id, replacing: old, gmailDraftID: GmailDraftID(saved.id),
                                                        gmailMessageID: GmailMessageID(returned.id),
                                                        gmailThreadID: returned.threadId.map { GmailThreadID($0) },
                                                        requestedAt: now)
            try context.store.updateSendProgress(op.id) {
                $0.wroteMessageIDs.append(returned.id)
                $0.recreateGoneDraft = false
                // The gone draft's threads were looked in just now, before creating it again
                $0.checkSentElsewhere = false
            }
            context.log.notice("draft \(draft.id.rawValue): no sent copy found; created the Gmail draft again")
            return .init(.release(at: now))
        } catch {
            return OperationDrainer.classify(error, now: now, limit: OperationDrainer.maxSendAttempts)
        }
    }

    // Looks for a sent copy three ways, since each can miss: Gmail's search by Message-ID (which can lag), the draft's
    // own message ids (a sent draft can keep its id but get a new Message-ID), and the thread's messages by Message-ID.
    // A look that fails makes the answer unknown, never "not sent".
    //
    // `elsewhere`, before a first send after the Gmail draft was gone: the thread is also read for a copy sent from
    // another Gmail client, in the same request, and so are the threads the gone Gmail drafts were in when the draft was
    // created again in another one. With a gone draft's thread unknown the answer is `.elsewhere(nil)`.
    func findSent(_ known: Known, elsewhere: SentElsewhere? = nil,
                  report: inout OperationDrainer.PassReport) async -> SentCheck {
        var failure: Error?
        var lookalike: GmailMessage?
        do {
            if let stub = try await sentCopy(of: known.messageIDs, report: &report) { return .sent(stub) }
        } catch {
            failure = error
        }
        for id in known.gmailMessageIDs {
            do {
                report.gmailCalls += 1
                let found = try await context.api.getMessage(id: id, format: .metadata, metadataHeaders: ["Message-ID"],
                                                             priority: .queue)
                if Self.isSent(found) { return .sent(found) }
            } catch GmailError.notFound {
                continue
            } catch {
                failure = failure ?? error
            }
        }
        var threads: [GmailThreadID] = []
        if let thread = known.threadID, !known.messageIDs.isEmpty || elsewhere != nil { threads.append(thread) }
        for thread in elsewhere?.threads ?? [] where !threads.contains(thread) { threads.append(thread) }
        let wanted = Set(known.messageIDs.map { $0.lowercased() })
        let headers = elsewhere == nil ? ["Message-ID"] : ["Message-ID"] + SentElsewhere.headers
        for thread in threads {
            do {
                report.gmailCalls += 1
                let found = try await context.api.getThread(id: thread.rawValue, format: .metadata,
                                                            metadataHeaders: headers, priority: .queue)
                if let copy = found.messages?.first(where: { candidate in
                    Self.isSent(candidate) && Self.header("Message-ID", of: candidate)
                        .map { wanted.contains(Self.bare($0).lowercased()) } == true
                }) {
                    return .sent(copy)
                }
                if let elsewhere, lookalike == nil { lookalike = found.messages?.first(where: elsewhere.matches) }
            } catch GmailError.notFound {
                // No thread left: nothing was sent in it. A copy sent from Gmail's own client stays in the draft's
                // thread, so that thread cannot be gone while it holds one
            } catch {
                failure = failure ?? error
            }
        }
        // Why: a likely copy holds the send even when another look failed; either way nothing is sent
        if let lookalike { return .elsewhere(lookalike) }
        if let elsewhere, elsewhere.cannotLook { return .elsewhere(nil) }
        if let failure { return .unknown(failure) }
        return .notFound
    }

    static func isSent(_ message: GmailMessage) -> Bool {
        let labels = Set(message.labelIds ?? [])
        return labels.contains("SENT") && !labels.contains("DRAFT")
    }

    // Looks in SENT for each Message-ID the message may have gone out with
    func sentCopy(of messageIDs: [String], report: inout OperationDrainer.PassReport) async throws -> GmailMessage? {
        for id in Self.uniqueMessageIDs(messageIDs) {
            report.gmailCalls += 1
            let found = try await context.api.listMessages(ListQuery(labelIDs: ["SENT"], q: "rfc822msgid:\(id)", maxResults: 5),
                                                           priority: .queue)
            if let first = found.messages?.first { return first }
        }
        return nil
    }

    private func delivered(_ op: OperationItem, _ sent: GmailMessage, draft: DraftListItem, message: LazyMessage,
                           removedDraftMessages: [GmailMessageID],
                           report: inout OperationDrainer.PassReport) async -> Decision {
        // Why: if recording the send here fails, the retry takes this answer instead of waiting and looking again
        do {
            let known = context.clock.now
            try context.store.updateSendProgress(op.id) {
                $0.sentMessageID = sent.id
                if $0.sentKnownAt == nil { $0.sentKnownAt = known }
            }
        } catch {
            context.log.notice("draft \(draft.id.rawValue): the sent copy's id was not kept with the send")
        }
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
            let fetched = try await context.api.getMessage(id: stub.id, format: .full, metadataHeaders: [],
                                                           priority: .queue)
            report.gmailCalls += BodyPartFetcher.requestable(fetched).count
            // Why: a body part Gmail sends by attachment ID would otherwise be stored as a file; if it cannot be read
            // now, our own copy below holds the whole body
            let full = try await BodyPartFetcher.fill(fetched, api: context.api, priority: .queue, log: context.log,
                                                      account: context.account)
            // Why: a part Gmail refused or that is too large would be stored as a file; our own copy is whole
            if BodyPartFetcher.pending(full).isEmpty { return try GmailMapper.messageUpsert(full, includeBody: true) }
            context.log.notice("draft \(draft.id.rawValue): sent copy has a body part not served; using our own")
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

    func presence(_ id: GmailDraftID, format: MessageFormat = .metadata,
                  report: inout OperationDrainer.PassReport) async -> Presence {
        do {
            report.gmailCalls += 1
            return .exists(try await context.api.getDraft(id: id.rawValue, format: format))
        } catch GmailError.notFound {
            return .gone
        } catch {
            return .unknown(error)
        }
    }

    // Fate of an earlier send is unknown and the check failed: release, never count a failure. A check Gmail keeps
    // refusing ends the send a day after its last drafts.send, like a send whose copy never turned up, so it is a
    // visible failure and not "sending" for good. A check that never reached Gmail (offline, rate limited, signed
    // out) only waits.
    func lookAgainLater(_ op: OperationItem, _ error: Error, issuedAt: Date?) -> Decision {
        let now = context.clock.now
        var decision = OperationDrainer.classify(error, now: now, limit: .max)
        switch decision.disposition {
        case .fail, .partial, .retry, .complete, .cancel:
            if let issuedAt, now.timeIntervalSince(issuedAt) >= Self.unconfirmedGiveUpAfter {
                context.log.notice("op \(op.id.rawValue): the check still fails a day after the last unconfirmed send")
                return .init(.fail(code: "send_unconfirmed", message: MailStore.unconfirmedSendError))
            }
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
