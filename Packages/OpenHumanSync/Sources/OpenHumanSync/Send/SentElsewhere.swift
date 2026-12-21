import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanMIME
import OpenHumanStore

// A draft sent from one of Gmail's own clients (web or phone) stays in its thread, but the sent copy gets a new message
// id and a Message-ID header Gmail generates in place of the draft's. Neither id finds it. What is left is a message
// sent in that thread after the draft was last known to exist, with the draft's subject and recipients.
struct SentElsewhere: Sendable {
    // Why: Gmail's clock and this Mac's can differ; an earlier bound only makes the match more careful
    static let clockMargin: TimeInterval = 300
    static let headers = ["Subject", "To", "Cc", "Bcc"]
    static let replyPrefixes = ["re:", "fwd:", "fw:", "aw:", "sv:", "wg:", "tr:"]

    let subject: String
    // To, Cc and Bcc
    let recipients: Set<String>
    // To and Cc: a sent copy may not show Bcc
    let visibleRecipients: Set<String>
    let after: Date?
    let excluded: Set<String>

    init(content: DraftContent, after seen: Date?, excluding ids: [String] = []) {
        subject = Self.normalizedSubject(content.subject)
        visibleRecipients = Self.emails(content.to + content.cc)
        recipients = visibleRecipients.union(Self.emails(content.bcc))
        after = seen.map { $0.addingTimeInterval(-Self.clockMargin) }
        excluded = Set(ids)
    }

    init(draft: DraftListItem, after seen: Date?) {
        self.init(content: draft.content, after: seen, excluding: [draft.replyToMessageID?.rawValue].compactMap { $0 })
    }

    // A copy with no date counts: a match only holds the send for the user to confirm
    func matches(_ message: GmailMessage) -> Bool {
        guard SendPipeline.isSent(message), !excluded.contains(message.id) else { return false }
        if let after, let date = message.internalDateValue, date < after { return false }
        guard Self.normalizedSubject(SendPipeline.header("Subject", of: message)) == subject else { return false }
        let shown = addresses("To", of: message).union(addresses("Cc", of: message))
        let hidden = addresses("Bcc", of: message)
        if shown.union(hidden) == recipients { return true }
        return hidden.isEmpty && shown == visibleRecipients
    }

    private func addresses(_ name: String, of message: GmailMessage) -> Set<String> {
        guard let value = SendPipeline.header(name, of: message) else { return [] }
        return Self.emails(AddressParser.parseList(value).addresses)
    }

    static func emails(_ list: [EmailAddress]) -> Set<String> {
        Set(list.map { $0.email.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty })
    }

    // Case, runs of spaces and reply or forward prefixes do not count
    static func normalizedSubject(_ raw: String?) -> String {
        var subject = HeaderDecoder.decode(raw ?? "").lowercased()
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var trimmed = true
        while trimmed {
            trimmed = false
            for prefix in replyPrefixes where subject.hasPrefix(prefix) {
                subject = String(subject.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                trimmed = true
            }
        }
        return subject
    }
}
