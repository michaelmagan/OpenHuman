import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanMIME
import OpenHumanStore

struct HistoryBatch: Sendable, Equatable {
    var addedMessageIDs: [String] = []
    var deletedMessageIDs: [String] = []
    var labelDeltas: [LabelDelta] = []
    // Why: a message this batch adds is fetched whole, unless it is already stored; then only these carry its changes
    var addedLabelDeltas: [LabelDelta] = []
    var touchesDrafts = false
    var draftTouchedMessageIDs: Set<String> = []
    var addedHistoryIDs: [String: HistoryID] = [:]
    var unknownLabelIDs: Set<String> = []
    var deleteHistoryID: HistoryID?

    static func == (a: HistoryBatch, b: HistoryBatch) -> Bool {
        a.addedMessageIDs == b.addedMessageIDs && a.deletedMessageIDs == b.deletedMessageIDs
            && a.labelDeltas.map(DeltaKey.init) == b.labelDeltas.map(DeltaKey.init)
            && a.addedLabelDeltas.map(DeltaKey.init) == b.addedLabelDeltas.map(DeltaKey.init)
            && a.touchesDrafts == b.touchesDrafts
            && a.draftTouchedMessageIDs == b.draftTouchedMessageIDs
            && a.addedHistoryIDs == b.addedHistoryIDs
            && a.unknownLabelIDs == b.unknownLabelIDs && a.deleteHistoryID == b.deleteHistoryID
    }

    private struct DeltaKey: Equatable {
        var id: String, history: UInt64, added: [String], removed: [String], full: [String]?
        init(_ d: LabelDelta) {
            id = d.gmailMessageID.rawValue; history = d.historyID.rawValue
            added = d.added.map(\.rawValue); removed = d.removed.map(\.rawValue); full = d.fullSetIfKnown?.map(\.rawValue)
        }
    }
}

enum GmailMapperError: Error, Equatable {
    case missingField(String)
}

enum GmailMapper {
    // Why: unconfirmed whether history labelsAdded/Removed message.labelIds is the set after the change; deltas use add/remove only
    static let trustHistoryLabelSnapshots = false

    static let searchTextCap = 32 * 1024

    static func labelUpsert(_ l: GmailLabel) -> LabelUpsert {
        LabelUpsert(gmailLabelID: GmailLabelID(l.id), name: l.name, type: l.type == "system" ? "system" : "user",
                    colorBackground: l.color?.backgroundColor, colorText: l.color?.textColor,
                    labelListVisibility: l.labelListVisibility, messageListVisibility: l.messageListVisibility,
                    threadsTotal: l.threadsTotal, threadsUnread: l.threadsUnread)
    }

    static func messageUpsert(_ m: GmailMessage, includeBody: Bool) throws -> MessageUpsert {
        guard let thread = m.threadId else { throw GmailMapperError.missingField("messages/\(m.id).threadId") }
        guard let history = m.historyIDValue else { throw GmailMapperError.missingField("messages/\(m.id).historyId") }
        guard let date = m.internalDateValue else { throw GmailMapperError.missingField("messages/\(m.id).internalDate") }
        var upsert = MessageUpsert(gmailMessageID: GmailMessageID(m.id), gmailThreadID: GmailThreadID(thread),
                                   historyID: history, internalDate: date,
                                   labelIDs: (m.labelIds ?? []).map { GmailLabelID($0) },
                                   snippet: m.snippet ?? "", sizeEstimate: m.sizeEstimate ?? 0)
        guard let payload = m.payload else { return upsert }
        let options = MIMEParseOptions(body: includeBody, attachmentData: false)
        let parsed = try MIMEParser.parse(gmailPayload: payload.mimePart(includeBody: includeBody), options: options)
        upsert.headers = headers(parsed)
        if includeBody {
            let (body, attachments) = bodyUpsert(parsed)
            upsert.body = body
            upsert.attachments = attachments
        }
        return upsert
    }

    static func headers(_ p: ParsedMessage) -> MessageHeaderFields {
        MessageHeaderFields(subject: p.subject, from: p.from, to: p.to, cc: p.cc, bcc: p.bcc, replyTo: p.replyTo,
                            date: p.date, messageID: p.messageID, inReplyTo: p.inReplyTo, references: p.references,
                            listID: p.listID, listUnsubscribe: p.listUnsubscribe, listUnsubscribePost: p.listUnsubscribePost)
    }

    static func bodyTextFormat(_ format: TextPartFormat) -> BodyTextFormat {
        switch format {
        case .fixed: .fixed
        case .flowed(let delSp): delSp ? .flowedDelSp : .flowed
        }
    }

    static func bodyUpsert(_ parsed: ParsedMessage) -> (MessageBodyUpsert, [AttachmentUpsert]) {
        let format = bodyTextFormat(parsed.textFormat)
        let logical = parsed.textBody.map { text -> String in
            switch parsed.textFormat {
            case .fixed: text
            case .flowed(let delSp): FlowedText.decode(text, delSp: delSp)
            }
        }
        let text = logical ?? parsed.htmlBody.map { HTMLText.extract($0) } ?? ""
        let body = MessageBodyUpsert(html: parsed.htmlBody, text: parsed.textBody,
                                     hasCalendarInvite: hasCalendarPart(parsed), decodeWarnings: parsed.warnings,
                                     searchText: utf8Prefix(text, maxBytes: searchTextCap),
                                     textFormat: parsed.textBody == nil ? .fixed : format)
        let attachments = parsed.attachments.map {
            AttachmentUpsert(partID: $0.partID, gmailAttachmentID: $0.gmailAttachmentID, filename: $0.filename,
                             mimeType: $0.mimeType, size: $0.size, contentID: $0.contentID, isInline: $0.isInline)
        }
        return (body, attachments)
    }

    static func hasCalendarPart(_ parsed: ParsedMessage) -> Bool {
        if !parsed.calendarParts.isEmpty { return true }
        return parsed.attachments.contains { a in
            let mime = a.mimeType.lowercased()
            return mime == "text/calendar" || mime == "application/ics" || a.filename.lowercased().hasSuffix(".ics")
        }
    }

    static func labelDeltas(_ records: [GmailHistoryRecord], knownLabelIDs: Set<String>) -> HistoryBatch {
        var batch = HistoryBatch()
        var added: [String] = [], addedSet = Set<String>()
        var deletedSet = Set<String>()
        var deltas: [LabelDelta] = []
        var maxDelete: UInt64?
        func note(_ message: GmailMessage, _ labels: [String]) {
            let all = (message.labelIds ?? []) + labels
            if all.contains("DRAFT") {
                batch.touchesDrafts = true
                batch.draftTouchedMessageIDs.insert(message.id)
            }
            for id in all where !knownLabelIDs.contains(id) { batch.unknownLabelIDs.insert(id) }
        }
        let ordered = records.sorted { (UInt64($0.id) ?? 0) < (UInt64($1.id) ?? 0) }
        for record in ordered {
            let h = UInt64(record.id) ?? 0
            for ref in record.messagesAdded ?? [] {
                note(ref.message, [])
                if addedSet.insert(ref.message.id).inserted {
                    added.append(ref.message.id)
                    batch.addedHistoryIDs[ref.message.id] = HistoryID(h)
                }
            }
            for ref in record.messagesDeleted ?? [] {
                note(ref.message, [])
                if deletedSet.insert(ref.message.id).inserted { batch.deletedMessageIDs.append(ref.message.id) }
                maxDelete = max(maxDelete ?? 0, h)
            }
            for change in record.labelsAdded ?? [] {
                note(change.message, change.labelIds)
                deltas.append(LabelDelta(gmailMessageID: GmailMessageID(change.message.id), historyID: HistoryID(h),
                                         added: change.labelIds.map { GmailLabelID($0) }, removed: [],
                                         fullSetIfKnown: snapshot(change.message)))
            }
            for change in record.labelsRemoved ?? [] {
                note(change.message, change.labelIds)
                deltas.append(LabelDelta(gmailMessageID: GmailMessageID(change.message.id), historyID: HistoryID(h),
                                         added: [], removed: change.labelIds.map { GmailLabelID($0) },
                                         fullSetIfKnown: snapshot(change.message)))
            }
        }
        batch.addedMessageIDs = added.filter { !deletedSet.contains($0) }
        batch.labelDeltas = deltas.filter {
            !addedSet.contains($0.gmailMessageID.rawValue) && !deletedSet.contains($0.gmailMessageID.rawValue)
        }
        batch.addedLabelDeltas = deltas.filter {
            addedSet.contains($0.gmailMessageID.rawValue) && !deletedSet.contains($0.gmailMessageID.rawValue)
        }
        batch.deleteHistoryID = maxDelete.map { HistoryID($0) }
        return batch
    }

    static func remoteDraft(_ d: GmailDraft) throws -> RemoteDraftUpsert {
        guard let m = d.message else { throw GmailMapperError.missingField("drafts/\(d.id).message") }
        guard let thread = m.threadId else { throw GmailMapperError.missingField("drafts/\(d.id).message.threadId") }
        guard let payload = m.payload else { throw GmailMapperError.missingField("drafts/\(d.id).message.payload") }
        let parsed = try MIMEParser.parse(gmailPayload: payload.mimePart, options: .init(attachmentData: false))
        var extra: [String: String] = [:]
        for field in parsed.headers.fields {
            let lower = field.name.lowercased()
            guard lower.hasPrefix("x-openhuman-") || lower == "in-reply-to" || lower == "references" else { continue }
            if extra.keys.contains(where: { $0.lowercased() == lower }) { continue }
            extra[field.name] = field.value.trimmingCharacters(in: .whitespaces)
        }
        var text = parsed.textBody
        var plainTextOnly = false
        if case .flowed(let delSp) = parsed.textFormat, let flowed = parsed.textBody {
            text = FlowedText.decode(flowed, delSp: delSp)
            plainTextOnly = parsed.htmlBody == nil
        }
        let html = plainTextOnly ? "" : (parsed.htmlBody ?? textAsHTML(text ?? ""))
        let attachments = parsed.attachments.map {
            DraftAttachment(filename: $0.filename, mimeType: $0.mimeType, size: $0.size, contentID: $0.contentID,
                            isInline: $0.isInline)
        }
        let content = DraftContent(from: parsed.from, to: parsed.to, cc: parsed.cc, bcc: parsed.bcc,
                                   subject: parsed.subject, bodyHTML: html, bodyText: text,
                                   attachments: attachments)
        return RemoteDraftUpsert(gmailDraftID: GmailDraftID(d.id), gmailMessageID: GmailMessageID(m.id),
                                 gmailThreadID: GmailThreadID(thread), content: content, extraHeaders: extra)
    }

    static func uploadedDraftEcho(gmailDraftID: GmailDraftID, message returned: GmailMessage, threadID: String,
                                  labelIDs: [String], historyID: HistoryID?, draftMessage: DraftMessage,
                                  rawSize: Int, appliedLabelAdd: Set<String>, appliedLabelRemove: Set<String>)
        -> DraftEchoCache.Entry {
        let outgoing = draftMessage.outgoing
        var extra: [String: String] = [:]
        if let inReplyTo = outgoing.inReplyTo { extra["In-Reply-To"] = inReplyTo }
        if !outgoing.references.isEmpty { extra["References"] = outgoing.references.joined(separator: " ") }
        for field in outgoing.extraHeaders {
            let lower = field.name.lowercased()
            guard lower.hasPrefix("x-openhuman-") || lower == "in-reply-to" || lower == "references" else { continue }
            if extra.keys.contains(where: { $0.lowercased() == lower }) { continue }
            extra[field.name] = field.value.trimmingCharacters(in: .whitespaces)
        }
        let draftAttachments = outgoing.attachments.map {
            DraftAttachment(filename: $0.filename, mimeType: $0.mimeType, size: $0.data.count,
                            contentID: $0.contentID, isInline: $0.isInline)
        }
        let content = DraftContent(from: outgoing.from, to: outgoing.to, cc: outgoing.cc, bcc: outgoing.bcc,
                                   subject: outgoing.subject, bodyHTML: outgoing.htmlBody ?? "",
                                   bodyText: outgoing.textBody, attachments: draftAttachments)
        let gmailMessageID = GmailMessageID(returned.id)
        let gmailThreadID = GmailThreadID(threadID)
        let remoteDraft = RemoteDraftUpsert(gmailDraftID: gmailDraftID, gmailMessageID: gmailMessageID,
                                            gmailThreadID: gmailThreadID, content: content, extraHeaders: extra)

        let format = bodyTextFormat(outgoing.textFormat)
        let text = outgoing.textBody ?? outgoing.htmlBody.map { HTMLText.extract($0) } ?? ""
        let searchText = utf8Prefix(text, maxBytes: searchTextCap)
        let hasInvite = outgoing.attachments.contains { a in
            let mime = a.mimeType.lowercased()
            return mime == "text/calendar" || mime == "application/ics" || a.filename.lowercased().hasSuffix(".ics")
        }
        let body = MessageBodyUpsert(html: outgoing.htmlBody, text: outgoing.textBody, hasCalendarInvite: hasInvite,
                                     decodeWarnings: [], searchText: searchText,
                                     textFormat: outgoing.textBody == nil ? .fixed : format)
        let attachments = outgoing.attachments.enumerated().map { index, a in
            AttachmentUpsert(partID: "\(index + 1)", gmailAttachmentID: nil, filename: a.filename, mimeType: a.mimeType,
                             size: a.data.count, contentID: a.contentID, isInline: a.isInline)
        }
        let headers = MessageHeaderFields(subject: outgoing.subject, from: outgoing.from, to: outgoing.to,
                                          cc: outgoing.cc, bcc: outgoing.bcc, replyTo: outgoing.replyTo,
                                          date: outgoing.date, messageID: outgoing.messageID,
                                          inReplyTo: outgoing.inReplyTo, references: outgoing.references,
                                          listID: nil, listUnsubscribe: nil, listUnsubscribePost: nil)
        let snippet = returned.snippet.flatMap { $0.isEmpty ? nil : $0 } ?? String(searchText.prefix(100))
        let labels = labelIDs.contains("DRAFT") ? labelIDs : (["DRAFT"] + labelIDs)
        var messageUpsert = MessageUpsert(
            gmailMessageID: gmailMessageID, gmailThreadID: gmailThreadID,
            historyID: historyID ?? returned.historyIDValue ?? HistoryID(0),
            internalDate: returned.internalDateValue ?? outgoing.date,
            labelIDs: labels.map { GmailLabelID($0) }, snippet: snippet,
            sizeEstimate: returned.sizeEstimate ?? rawSize)
        messageUpsert.headers = headers
        messageUpsert.body = body
        messageUpsert.attachments = attachments

        let hasAgentMarker = extra.keys.contains { $0.caseInsensitiveCompare(DraftMessage.originHeader) == .orderedSame }
            || draftMessage.markerLabels.contains(OHGmailLabels.agent)
        return DraftEchoCache.Entry(gmailDraftID: gmailDraftID, gmailMessageID: gmailMessageID,
                                    remoteDraft: remoteDraft, messageUpsert: messageUpsert,
                                    appliedLabelAdd: appliedLabelAdd, appliedLabelRemove: appliedLabelRemove,
                                    hasAgentMarker: hasAgentMarker)
    }

    static func textAsHTML(_ text: String) -> String {
        var out = ""
        for ch in text {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "\r\n", "\n": out += "<br>"
            case "\r": break
            default: out.append(ch)
            }
        }
        return out
    }

    static func utf8Prefix(_ text: String, maxBytes: Int) -> String {
        let utf8 = text.utf8
        guard utf8.count > maxBytes else { return text }
        var remaining = maxBytes
        var end = text.startIndex
        while end < text.endIndex {
            let next = text.index(after: end)
            let length = utf8.distance(from: end, to: next)
            if length > remaining { break }
            remaining -= length
            end = next
        }
        return String(text[..<end])
    }

    private static func snapshot(_ message: GmailMessage) -> [GmailLabelID]? {
        guard trustHistoryLabelSnapshots, let ids = message.labelIds else { return nil }
        return ids.map { GmailLabelID($0) }
    }
}

extension GmailMessagePart {
    var mimePart: GmailPayloadPart {
        mimePart(includeBody: true)
    }

    func mimePart(includeBody: Bool) -> GmailPayloadPart {
        let body = includeBody ? self.body : nil
        return GmailPayloadPart(partID: partId, mimeType: mimeType, filename: filename,
                                headers: (headers ?? []).map { MIMEHeaderField(name: $0.name, value: $0.value) },
                                attachmentID: body?.attachmentId, size: body?.size, data: body?.data,
                                parts: includeBody ? (parts ?? []).map(\.mimePart) : [])
    }
}
