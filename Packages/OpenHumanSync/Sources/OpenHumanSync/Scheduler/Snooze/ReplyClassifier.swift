import Foundation
import OpenHumanCore
import OpenHumanGmail

/// Tells automated mail (auto-replies, no-reply senders, calendar responses) from replies. When unsure a message
/// counts as a reply: hiding a person's reply is worse than one extra return.
enum ReplyClassifier {
    static let headers = ["From", "Auto-Submitted", "X-Autoreply", "X-Autorespond", "Precedence", "Content-Type"]

    static func header(_ name: String, in list: [GmailHeader]) -> String? {
        list.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func isAutomated(sender: String) -> Bool {
        AutomatedSender.isAutomatedReply(from: sender)
    }

    static func isAutomated(_ message: GmailMessage) -> Bool {
        let list = message.payload?.headers ?? []
        if let from = header("From", in: list), let address = address(in: from) {
            if AutomatedSender.isBounce(address) { return false }
            if AutomatedSender.isAutomated(address) { return true }
        }
        // Why: a delivery report is news the user waits for, even though a robot sent it with auto headers
        let type = (header("Content-Type", in: list) ?? message.payload?.mimeType ?? "").lowercased()
        if type.hasPrefix("multipart/report") { return false }
        if let value = header("Auto-Submitted", in: list), value.lowercased() != "no" { return true }
        if header("X-Autoreply", in: list) != nil || header("X-Autorespond", in: list) != nil { return true }
        if header("Precedence", in: list)?.lowercased() == "auto_reply" { return true }
        if type.hasPrefix("text/calendar") || hasCalendarPart(message.payload) { return true }
        return false
    }

    /// A metadata fetch shows no MIME parts; a multipart message other than a delivery report may still hold a
    /// calendar response.
    static func mayHideCalendarPart(_ message: GmailMessage) -> Bool {
        let type = (header("Content-Type", in: message.payload?.headers ?? []) ?? message.payload?.mimeType ?? "").lowercased()
        return type.hasPrefix("multipart/") && !type.hasPrefix("multipart/report") && message.payload?.parts == nil
    }

    private static func hasCalendarPart(_ part: GmailMessagePart?) -> Bool {
        guard let part else { return false }
        if part.mimeType?.lowercased().hasPrefix("text/calendar") == true { return true }
        return (part.parts ?? []).contains { hasCalendarPart($0) }
    }

    static func address(in from: String) -> String? {
        if let open = from.lastIndex(of: "<"), let close = from.lastIndex(of: ">"), open < close {
            return String(from[from.index(after: open)..<close]).trimmingCharacters(in: .whitespaces).lowercased()
        }
        let trimmed = from.trimmingCharacters(in: .whitespaces).lowercased()
        return trimmed.contains("@") ? trimmed : nil
    }
}
