import Foundation
import OpenHumanCore
import OpenHumanGmail

public struct FakeGmailAttachment: Sendable, Hashable {
    public var filename: String
    public var mimeType: String
    public var data: Data
    public var contentID: String?
    // A part with a Content-ID that is still sent as `Content-Disposition: attachment`, outside multipart/related
    public var isAttachment: Bool

    public init(filename: String, mimeType: String, data: Data, contentID: String? = nil, isAttachment: Bool = false) {
        self.filename = filename
        self.mimeType = mimeType
        self.data = data
        self.contentID = contentID
        self.isAttachment = isAttachment
    }

    public static let tinyPNG = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!
}

extension FakeGmail {
    static func payload(headers: [GmailHeader], text: String, html: String?, attachments: [FakeGmailAttachment],
                        messageID: String) -> (GmailMessagePart, [String: Data]) {
        var stored: [String: Data] = [:]
        func leaf(_ id: String, _ type: String, _ content: String) -> GmailMessagePart {
            GmailMessagePart(partId: id, mimeType: type, filename: "",
                             headers: [GmailHeader(name: "Content-Type", value: "\(type); charset=\"UTF-8\"")],
                             body: GmailMessagePartBody(size: content.utf8.count, data: Base64URL.encode(Data(content.utf8))))
        }
        func bodyPart(_ id: String) -> GmailMessagePart {
            guard let html else { return leaf(id, "text/plain", text) }
            return GmailMessagePart(partId: id, mimeType: "multipart/alternative", filename: "",
                                    headers: [GmailHeader(name: "Content-Type", value: "multipart/alternative; boundary=\"alt\"")],
                                    body: GmailMessagePartBody(size: 0),
                                    parts: [leaf("\(id).0", "text/plain", text), leaf("\(id).1", "text/html", html)])
        }
        func filePart(_ id: String, _ attachment: FakeGmailAttachment, index: Int) -> GmailMessagePart {
            let attachmentID = "ANGjdJ-fake-\(messageID)-\(index)"
            stored[attachmentID] = attachment.data
            var partHeaders = [
                GmailHeader(name: "Content-Type", value: "\(attachment.mimeType); name=\"\(attachment.filename)\""),
                GmailHeader(name: "Content-Transfer-Encoding", value: "base64"),
            ]
            if let cid = attachment.contentID {
                let disposition = attachment.isAttachment ? "attachment" : "inline"
                partHeaders.append(GmailHeader(name: "Content-Disposition",
                                               value: "\(disposition); filename=\"\(attachment.filename)\""))
                partHeaders.append(GmailHeader(name: "Content-ID", value: "<\(cid)>"))
            } else {
                partHeaders.append(GmailHeader(name: "Content-Disposition", value: "attachment; filename=\"\(attachment.filename)\""))
            }
            return GmailMessagePart(partId: id, mimeType: attachment.mimeType, filename: attachment.filename,
                                    headers: partHeaders,
                                    body: GmailMessagePartBody(attachmentId: attachmentID, size: attachment.data.count))
        }
        let inline = attachments.filter { $0.contentID != nil && !$0.isAttachment }
        let files = attachments.filter { $0.contentID == nil || $0.isAttachment }
        var index = 0
        let first: GmailMessagePart
        if inline.isEmpty {
            first = bodyPart("0")
        } else {
            var related = [bodyPart("0.0")]
            for (n, attachment) in inline.enumerated() {
                related.append(filePart("0.\(n + 1)", attachment, index: index))
                index += 1
            }
            first = GmailMessagePart(partId: "0", mimeType: "multipart/related", filename: "",
                                     headers: [GmailHeader(name: "Content-Type", value: "multipart/related; boundary=\"rel\"")],
                                     body: GmailMessagePartBody(size: 0), parts: related)
        }
        var parts = [first]
        for (n, attachment) in files.enumerated() {
            parts.append(filePart("\(n + 1)", attachment, index: index))
            index += 1
        }
        let root = GmailMessagePart(partId: "", mimeType: "multipart/mixed", filename: "",
                                    headers: headers + [GmailHeader(name: "Content-Type", value: "multipart/mixed; boundary=\"mix\"")],
                                    body: GmailMessagePartBody(size: 0), parts: parts)
        return (root, stored)
    }
}

extension FakeGmail {
    @discardableResult
    public func seedDraft(to: String = "bob@example.com", subject: String = "Synthetic draft",
                          body: String = "Synthetic draft body.",
                          attachments: [FakeGmailAttachment] = []) -> (draftID: String, messageID: String) {
        let (messageID, _) = deliver(from: accountEmail, to: to, subject: subject, body: body, labels: ["DRAFT"],
                                     attachments: attachments)
        let draftID = "r" + nextID()
        drafts[draftID] = messageID
        return (draftID, messageID)
    }

    // Sends a draft as Gmail's own clients (web, phone) do: the draft is removed and the sent copy stays in the draft's
    // thread under a new message id, with a Message-ID header Gmail generates in place of the draft's. Returns the
    // sent copy's id, or nil when there is no such draft.
    @discardableResult
    public func sendDraftFromGmailClient(id draftID: String, date: Date? = nil) -> String? {
        guard let old = drafts.removeValue(forKey: draftID), var message = messages[old] else { return nil }
        removeMessage(old)
        message.id = nextID()
        var headers = message.payload.headers ?? []
        headers.removeAll { $0.name.lowercased() == "message-id" }
        headers.append(GmailHeader(name: "Message-ID", value: "<client.\(message.id)@mail.fake.openhuman.invalid>"))
        message.payload.headers = headers
        message.labels = message.labels.subtracting(["DRAFT"]).union(["SENT"])
        message.internalDate = nextDate(date)
        insert(message)
        recordDeliveries(messageID: message.id, raw: Self.rawRFC822(message.payload))
        return message.id
    }

    // A sent copy's HTML part is then given by attachment ID alone, as Gmail does for large parts, and attachments.get
    // serves `html` for it. Nil sends copies as they are.
    public func setSentHTMLByAttachmentID(_ html: String?) { sentHTMLByAttachmentID = html }

    func serveSentHTMLByAttachmentID(_ messageID: String) {
        guard let html = sentHTMLByAttachmentID, var message = messages[messageID] else { return }
        let attachmentID = "ATT-sent-html-\(messageID)"
        func moved(_ part: GmailMessagePart) -> GmailMessagePart {
            var out = part
            if part.mimeType?.lowercased() == "text/html", part.body?.data != nil {
                out.body = GmailMessagePartBody(attachmentId: attachmentID, size: html.utf8.count)
            }
            out.parts = part.parts?.map(moved)
            return out
        }
        message.payload = moved(message.payload)
        message.attachments[attachmentID] = Data(html.utf8)
        messages[messageID] = message
    }

    // Replaces a draft's message with one of this payload, as an edit in another client does. `attachments` holds what
    // attachments.get serves for each attachment ID the payload names. Returns the new message ID.
    @discardableResult
    public func replaceDraft(id draftID: String, payload: GmailMessagePart,
                             attachments: [String: Data] = [:]) -> String? {
        guard let old = drafts[draftID], let oldMessage = messages[old] else { return nil }
        removeMessage(old)
        let (messageID, _) = deliver(payload: payload, labels: Array(oldMessage.labels.union(["DRAFT"])),
                                     threadID: oldMessage.threadID, attachments: attachments)
        drafts[draftID] = messageID
        return messageID
    }
}
