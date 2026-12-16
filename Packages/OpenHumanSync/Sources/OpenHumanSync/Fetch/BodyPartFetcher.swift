import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanMIME

// Gmail may leave a text or HTML body part out of a full message and give only an attachment ID for it, as it does
// for large parts. The parser names such parts and lists each as a file; this reads their bytes with attachments.get
// and puts them back into the message, so the next parse shows them as the body. A part Gmail will not serve stays a
// file the reader can open.
enum BodyPartFetcher {
    // A body part larger than this stays a file
    static let maxPartBytes = 8 * 1024 * 1024
    // Why: a message naming many such parts is unusual; the rest stay files rather than cost a request each
    static let maxPartsPerMessage = 4

    // The parts the parser leaves pending, read only for messages that hold a text part with no inline data
    static func pending(_ message: GmailMessage) -> [PendingBodyPart] {
        guard let payload = message.payload, mayHavePending(payload) else { return [] }
        let parsed = try? MIMEParser.parse(gmailPayload: payload.mimePart(includeBody: true),
                                           options: MIMEParseOptions(body: true, attachmentData: false))
        return Array((parsed?.pendingBodyParts ?? []).prefix(maxPartsPerMessage))
    }

    static func mayHavePending(_ part: GmailMessagePart) -> Bool {
        if let body = part.body, body.attachmentId != nil, body.data == nil,
           let type = part.mimeType?.lowercased(), type == "text/html" || type == "text/plain" {
            return true
        }
        return (part.parts ?? []).contains(where: mayHavePending)
    }

    // The pending parts `fill` would download for this message
    static func requestable(_ message: GmailMessage) -> [PendingBodyPart] {
        pending(message).filter { ($0.size ?? 0) <= maxPartBytes }
    }

    // How many attachments.get requests `fill` may send for these results
    static func requestCount(_ results: [BatchItemResult<GmailMessage>]) -> Int {
        results.reduce(0) { total, item in
            guard case .success(let message) = item.result else { return total }
            return total + requestable(message).count
        }
    }

    // Fills in the pending body parts of each message, or of those in `only`. A part Gmail will not serve (gone,
    // refused, unreadable or too large) is left out, and the parse lists it as a file. A failure that may pass (rate
    // limit, server error, a dropped connection) turns that message into a failed item, so the caller's retry path
    // downloads it again rather than storing a body without the part; after a failure other than a server error, the
    // remaining messages that need a part fail the same way without a request. Failures that stop every request
    // (offline, signed out, daily limit, cancelled) are thrown.
    static func fill(_ results: [BatchItemResult<GmailMessage>], api: any GmailAPI, priority: RequestPriority, log: Log,
                     account: AccountID, only: Set<String>? = nil) async throws -> [BatchItemResult<GmailMessage>] {
        var out = results
        var held: GmailError?
        for (index, item) in results.enumerated() {
            guard case .success(let message) = item.result, only?.contains(message.id) ?? true else { continue }
            if let held {
                if !requestable(message).isEmpty { out[index] = BatchItemResult(id: item.id, result: .failure(held)) }
                continue
            }
            do {
                let filled = try await filledCopy(message, api: api, priority: priority, log: log, account: account)
                if let filled { out[index] = BatchItemResult(id: item.id, result: .success(filled)) }
            } catch let error as GmailError where !error.abortsFanOut {
                out[index] = BatchItemResult(id: item.id, result: .failure(error))
                if case .server = error {} else { held = error }
            }
        }
        return out
    }

    // The message with its pending parts filled in. Throws what `fill` turns into a failed item, and what it throws.
    static func fill(_ message: GmailMessage, api: any GmailAPI, priority: RequestPriority, log: Log,
                     account: AccountID) async throws -> GmailMessage {
        try await filledCopy(message, api: api, priority: priority, log: log, account: account) ?? message
    }

    // The message with its pending parts filled in, or nil when none was downloaded
    private static func filledCopy(_ message: GmailMessage, api: any GmailAPI, priority: RequestPriority, log: Log,
                                   account: AccountID) async throws -> GmailMessage? {
        let parts = requestable(message)
        guard !parts.isEmpty, let payload = message.payload else { return nil }
        var data: [String: String] = [:]
        for part in parts {
            do {
                let bytes = try await api.getAttachment(messageID: message.id, attachmentID: part.attachmentID,
                                                        priority: priority)
                guard bytes.count <= maxPartBytes else { continue }
                data[part.partID] = Base64URL.encode(bytes)
            } catch let error as GmailError where error.abortsFanOut || AccountSyncer.retriesLater(error) {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                log.notice("account \(account.rawValue): body part of \(message.id) not served, listed as a file")
            }
        }
        guard !data.isEmpty else { return nil }
        var out = message
        out.payload = filled(payload, data)
        return out
    }

    private static func filled(_ part: GmailMessagePart, _ data: [String: String]) -> GmailMessagePart {
        var out = part
        if let bytes = data[part.partId ?? ""], part.body?.attachmentId != nil, part.body?.data == nil {
            out.body?.data = bytes
        }
        out.parts = part.parts?.map { filled($0, data) }
        return out
    }
}
