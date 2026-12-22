import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanStore

struct DraftUpload: Sendable {
    let context: DrainContext

    func run(_ op: OperationItem, draftID: DraftID, report: inout OperationDrainer.PassReport) async
        -> OperationDrainer.Decision {
        let now = context.clock.now
        var draft: DraftListItem
        do {
            guard let row = try context.store.draft(draftID) else {
                return .init(.fail(code: "draft_missing", message: "the draft no longer exists locally"))
            }
            draft = row
        } catch {
            return OperationDrainer.classify(error, now: now)
        }
        switch draft.state {
        case .sent:
            return .init(.cancel(code: "target_gone", message: "the draft was already sent"))
        case .discarded:
            if op.attempts > 0, draft.gmailDraftID == nil {
                do {
                    let account = try context.store.accounts().first { $0.id == context.account }
                    let messageID = DraftMessage.messageID(for: draft.id, from: DraftMessage.sender(draft, account: account))
                    if let orphan = try await findOrphan(messageID: messageID, report: &report) {
                        report.gmailCalls += 1
                        do { try await context.api.deleteDraft(id: orphan) } catch GmailError.notFound {}
                    }
                } catch {
                    return OperationDrainer.classify(error, now: now)
                }
            }
            return .init(.cancel(code: "target_gone", message: "the draft was discarded"))
        case .editing, .scheduled, .sending, .failed:
            break
        }
        do {
            let previousMessageID = draft.gmailMessageID
            var build = try await context.build(draft)
            var raw = try build.message.raw(forSend: false)
            let thread = draft.gmailThreadID?.rawValue
            var saved: GmailDraft
            var event: EngineEvent?
            if let existing = draft.gmailDraftID {
                do {
                    report.gmailCalls += 1
                    saved = try await context.api.updateDraft(id: existing.rawValue, rawRFC822: raw, threadID: thread)
                } catch GmailError.notFound {
                    // Why: an unchanged draft whose Gmail copy is gone was deleted elsewhere; only unsaved edits are
                    // worth creating it again for
                    guard draft.isDirty else {
                        context.log.notice("draft \(draft.id.rawValue): Gmail draft gone and nothing unsaved, not creating it again")
                        return .init(.cancel(code: MailStore.deletedElsewhere, message: "the draft was deleted elsewhere"))
                    }
                    switch try context.store.settleGoneGmailDraft(draft.id) {
                    case .notDirty:
                        context.log.notice("draft \(draft.id.rawValue): Gmail draft gone and synced since, not creating it again")
                        return .init(.cancel(code: MailStore.deletedElsewhere, message: "the draft was deleted elsewhere"))
                    case .kept(let stoppedASend):
                        // Why: only its schedule changed here, so it was most likely sent elsewhere; it is kept as a
                        // failed draft, as a send that finds its Gmail draft gone leaves it
                        context.log.notice("draft \(draft.id.rawValue): Gmail draft gone with only its schedule changed, not creating it again")
                        return .init(.cancel(code: "target_gone", message: "the Gmail draft was sent or deleted elsewhere"),
                                     event: stoppedASend ? .sendFailed(draft.id, MailStore.gmailDraftGoneSendError) : nil)
                    case .recreate(let unscheduled):
                        // Why: the row may have changed since it was read, its schedule cleared here or by the drafts
                        // sweep meanwhile, so the copy created now is built from the row as it is. A copy built from
                        // the old read could carry a schedule the row no longer has
                        guard let row = try context.store.draft(draftID) else {
                            return .init(.fail(code: "draft_missing", message: "the draft no longer exists locally"))
                        }
                        guard [.editing, .scheduled, .sending, .failed].contains(row.state) else {
                            return .init(.cancel(code: "target_gone", message: "the draft was sent or discarded meanwhile"))
                        }
                        // Why: the drafts sweep may have kept the row meanwhile (its text back to what was synced), and
                        // a kept draft is not created in Gmail again
                        guard row.isDirty else {
                            return .init(.cancel(code: "target_gone", message: "the draft was kept unchanged meanwhile"))
                        }
                        draft = row
                        if let held = try await heldAsSentElsewhere(draft, report: &report) { return held }
                        build = try await context.build(draft)
                        raw = try build.message.raw(forSend: false)
                        if unscheduled { event = .sendFailed(draft.id, MailStore.goneDraftUnscheduledError) }
                        context.log.notice("draft \(draft.id.rawValue): Gmail draft gone, creating it again\(unscheduled ? " without its schedule" : "")")
                        saved = try await create(raw, draft: draft, attempts: op.attempts, messageID: build.message.messageID,
                                                 report: &report)
                    }
                }
            } else {
                // Why: the drafts sync may have cleared the ids of a draft whose Gmail copy is gone
                if let held = try await heldAsSentElsewhere(draft, report: &report) { return held }
                saved = try await create(raw, draft: draft, attempts: op.attempts, messageID: build.message.messageID,
                                         report: &report)
            }
            let message = build.message
            guard let returned = saved.message else { throw GmailError.decoding("drafts: message missing") }
            context.noteUploaded(build, draft: draft.id, gmailMessageID: returned.id)
            let markers = await applyMarkers(message.markerLabels, to: returned, draft: draft, report: &report)
            let gmailDraftID = GmailDraftID(saved.id)
            let gmailMessageID = GmailMessageID(returned.id)
            let echo: OperationDrainer.DraftEcho?
            if let markers, let threadID = returned.threadId ?? draft.gmailThreadID?.rawValue {
                let entry = GmailMapper.uploadedDraftEcho(
                    gmailDraftID: gmailDraftID, message: returned, threadID: threadID, labelIDs: markers.labelIDs,
                    historyID: markers.historyID, draftMessage: message, rawSize: raw.count,
                    appliedLabelAdd: markers.added, appliedLabelRemove: markers.removed)
                echo = .uploaded(draftID: draft.id, entry: entry, replacedMessageID: previousMessageID)
            } else {
                echo = nil
            }
            return .init(.complete(.draftSaved(gmailDraftID: gmailDraftID, gmailMessageID: gmailMessageID,
                                               version: draft.localVersion,
                                               gmailThreadID: returned.threadId.map { GmailThreadID($0) })),
                         event: event, draftEcho: echo)
        } catch {
            return OperationDrainer.classify(error, now: now)
        }
    }

    // Why: a Gmail copy of this draft was found gone while it had edits here. It may have been sent from another Gmail
    // client, which leaves the sent copy in its thread under new ids. Created in Gmail again, the draft would be back in
    // Drafts on every device and could be sent a second time, so the gone copies' threads are read first, and a likely
    // copy keeps the draft here, failed with a warning. The warning does not answer a Send press, so the next Send
    // looks again before it counts as confirmed. A send waiting on this upload looks for itself, with what it knows of
    // earlier sends, and the user's earlier warning is not repeated for a copy already looked for
    private func heldAsSentElsewhere(_ draft: DraftListItem, report: inout OperationDrainer.PassReport) async throws
        -> OperationDrainer.Decision? {
        guard draft.state != .sending, let check = try context.store.goneDraftCheck(draft.id)?.unlooked,
              !check.copies.isEmpty else { return nil }
        let look = SentElsewhere(draft: draft, after: check.earliestSeen, threads: check.threadIDs,
                                 threadUnknown: check.threadUnknown)
        var copy: GmailMessage?
        for thread in look.threads where copy == nil {
            report.gmailCalls += 1
            do {
                let found = try await context.api.getThread(id: thread.rawValue, format: .metadata,
                                                            metadataHeaders: SentElsewhere.headers, priority: .queue)
                copy = found.messages?.first(where: look.matches)
            } catch GmailError.notFound {
                // No thread left: nothing was sent in it
            }
        }
        guard let copy else {
            // A send of the draft still looks, and holds when a thread was never known
            try context.store.markGoneDraftLooked(draft.id)
            return nil
        }
        // Not held when a send started, or the draft was saved, sent or discarded meanwhile: the send looks itself
        guard try context.store.holdGoneDraftAsSentElsewhere(draft.id) else { return nil }
        context.log.notice("draft \(draft.id.rawValue): \(copy.id) in a gone copy's thread has its subject and recipients; not creating it again")
        return .init(.cancel(code: "target_gone", message: "a copy may already have been sent from another Gmail client"),
                     event: .sendFailed(draft.id, MailStore.heldAsSentElsewhereError))
    }

    private func create(_ raw: Data, draft: DraftListItem, attempts: Int, messageID: String,
                        report: inout OperationDrainer.PassReport) async throws -> GmailDraft {
        let thread = draft.gmailThreadID?.rawValue
        if attempts > 0, let orphan = try await findOrphan(messageID: messageID, report: &report) {
            context.log.notice("draft \(draft.id.rawValue): adopting the Gmail draft an earlier attempt created")
            report.gmailCalls += 1
            return try await context.api.updateDraft(id: orphan, rawRFC822: raw, threadID: thread)
        }
        report.gmailCalls += 1
        return try await context.api.createDraft(rawRFC822: raw, threadID: thread)
    }

    func findOrphan(messageID: String, report: inout OperationDrainer.PassReport) async throws -> String? {
        let bare = messageID.trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
        report.gmailCalls += 1
        let page = try await context.api.listDrafts(pageToken: nil, q: "rfc822msgid:\(bare)", maxResults: 10)
        for candidate in page.drafts ?? [] {
            report.gmailCalls += 1
            let draft: GmailDraft
            do { draft = try await context.api.getDraft(id: candidate.id, format: .metadata) } catch GmailError.notFound { continue }
            let header = draft.message?.payload?.headers?.first { $0.name.caseInsensitiveCompare("Message-ID") == .orderedSame }
            if header?.value.trimmingCharacters(in: CharacterSet(charactersIn: "<> ")) == bare { return candidate.id }
        }
        return nil
    }

    private struct MarkerResult: Sendable {
        let labelIDs: [String]
        let added: Set<String>
        let removed: Set<String>
        let historyID: HistoryID?
    }

    private func applyMarkers(_ wanted: [String], to message: GmailMessage, draft: DraftListItem,
                              report: inout OperationDrainer.PassReport) async -> MarkerResult? {
        do {
            var current = message.labelIds
            let mayHaveMarkers = !wanted.isEmpty || DraftMessage.needsMarkerStrip(draft, currentLabelNames: [])
            if current == nil {
                guard mayHaveMarkers else {
                    return MarkerResult(labelIDs: ["DRAFT"], added: [], removed: [], historyID: message.historyIDValue)
                }
                report.gmailCalls += 1
                current = try await context.api.getMessage(id: message.id, format: .minimal, metadataHeaders: [],
                                                           priority: .queue).labelIds
            }
            let baseLabels = current ?? ["DRAFT"]
            let currentByName = try context.labels.names(of: baseLabels)
            let missing = wanted.filter { currentByName[$0] == nil }
            let stale = currentByName.filter { DraftMessage.isMarkerLabel($0.key) && !wanted.contains($0.key) }
                .sorted { $0.key < $1.key }.map(\.value)
            guard !missing.isEmpty || !stale.isEmpty else {
                return MarkerResult(labelIDs: baseLabels, added: [], removed: [], historyID: message.historyIDValue)
            }
            let add = try await context.labels.ensure(missing, report: &report)
            report.gmailCalls += 1
            let modified = try await context.api.modifyMessage(id: message.id, add: add, remove: stale)
            let finalLabels = modified.labelIds ?? Array(Set(baseLabels).union(add).subtracting(stale)).sorted()
            return MarkerResult(labelIDs: finalLabels, added: Set(add), removed: Set(stale),
                                historyID: modified.historyIDValue ?? message.historyIDValue)
        } catch {
            context.log.notice("draft \(draft.id.rawValue): marker labels not applied (\(OperationDrainer.code(error)))")
            return nil
        }
    }
}
