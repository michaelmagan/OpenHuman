import Foundation

/// Sender addresses that machines write from. One list for every feature that has to tell people from robots.
public enum AutomatedSender {
    public static let prefixes = ["noreply", "no-reply", "no_reply", "donotreply", "do-not-reply", "do_not_reply",
                                  "mailer-daemon", "postmaster", "notifications", "notification", "bounce"]

    public static let bouncePrefixes = ["mailer-daemon", "postmaster"]

    public static func localPart(_ email: String) -> String {
        email.lowercased().split(separator: "@").first.map(String.init) ?? ""
    }

    public static func isAutomated(_ email: String) -> Bool {
        let local = localPart(email)
        return prefixes.contains { local.hasPrefix($0) }
    }

    /// Delivery failures come from robots but are news the user waits for, so they are not automated replies.
    public static func isBounce(_ email: String) -> Bool {
        let local = localPart(email)
        return bouncePrefixes.contains { local.hasPrefix($0) }
    }

    /// For reminders: a no-reply style sender, but never a bounce.
    public static func isAutomatedReply(from email: String) -> Bool {
        isAutomated(email) && !isBounce(email)
    }
}
