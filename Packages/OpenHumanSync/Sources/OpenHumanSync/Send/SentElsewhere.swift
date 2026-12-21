import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanMIME
import OpenHumanStore

// A draft sent from one of Gmail's own clients (web or phone) stays in its thread, but the sent copy gets a new message
// id and a Message-ID header Gmail generates in place of the draft's. Neither id finds it. What is left is a message
// sent in that thread after the draft was last known to exist, with the draft's subject and recipients. Recipients
// changed on the phone before sending are not recognised: the match stays narrow, since a match holds the send.
struct SentElsewhere: Sendable {
    // Why: the time a draft was last known to exist is often this Mac's clock, and the copy is dated by Gmail's. The
    // margin covers the difference between the two clocks and the moments between Gmail answering and the time being
    // written here. A larger one would also take a reply the user sent in the thread a few minutes before saving this
    // draft for its copy, which holds the send for a confirmation it does not need
    static let clockMargin: TimeInterval = 120
    static let headers = ["Subject", "To", "Cc", "Bcc"]
    static let replyPrefixes = ["re", "fwd", "fw", "aw", "sv", "wg", "tr"]

    let subject: String
    // To, Cc and Bcc
    let recipients: Set<String>
    // To and Cc: a sent copy may not show Bcc
    let visibleRecipients: Set<String>
    let after: Date?
    let excluded: Set<String>
    // Where the copy is looked for: the threads of the Gmail drafts that were gone, not the one Gmail gives a draft
    // created again
    let threads: [GmailThreadID]
    // A gone draft's thread was never known: the copy cannot be looked for
    let threadUnknown: Bool

    init(content: DraftContent, after seen: Date?, excluding ids: [String] = [], threads: [GmailThreadID] = [],
         threadUnknown: Bool = false) {
        subject = Self.normalizedSubject(content.subject)
        visibleRecipients = Self.emails(content.to + content.cc)
        recipients = visibleRecipients.union(Self.emails(content.bcc))
        after = seen.map { $0.addingTimeInterval(-Self.clockMargin) }
        excluded = Set(ids)
        self.threads = threads
        self.threadUnknown = threadUnknown
    }

    init(draft: DraftListItem, after seen: Date?, threads: [GmailThreadID], threadUnknown: Bool) {
        self.init(content: draft.content, after: seen, excluding: [draft.replyToMessageID?.rawValue].compactMap { $0 },
                  threads: threads, threadUnknown: threadUnknown)
    }

    // A send's check: the threads its progress names, or the draft's own thread when none is named
    init(draft: DraftListItem, progress: SendProgress) {
        let named = progress.elsewhereThreadIDs.map { GmailThreadID($0) }
        let threads = named.isEmpty ? [draft.gmailThreadID].compactMap { $0 } : named
        self.init(draft: draft, after: progress.draftSeenAt, threads: threads,
                  threadUnknown: progress.elsewhereThreadUnknown)
    }

    // There is a thread the copy could be in that no look can reach
    var cannotLook: Bool { threadUnknown || threads.isEmpty }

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

    // Case, runs of spaces and reply or forward prefixes ("Re:", "RE :", "Re[2]:", "Fwd:") do not count
    static func normalizedSubject(_ raw: String?) -> String {
        var subject = Substring(HeaderDecoder.decode(raw ?? "").lowercased()
            .split(whereSeparator: \.isWhitespace).joined(separator: " "))
        while let rest = droppingPrefix(subject) { subject = rest }
        return String(subject)
    }

    private static func droppingPrefix(_ subject: Substring) -> Substring? {
        for word in replyPrefixes where subject.hasPrefix(word) {
            var rest = subject.dropFirst(word.count)
            if rest.first == "[", let close = rest.firstIndex(of: "]"),
               rest[rest.index(after: rest.startIndex)..<close].allSatisfy(\.isNumber) {
                rest = rest[rest.index(after: close)...]
            }
            rest = rest.drop { $0 == " " }
            guard rest.first == ":" else { continue }
            return rest.dropFirst().drop { $0 == " " }
        }
        return nil
    }
}
