import Foundation
import OpenHumanCore

/// What a reminder should do now, decided from Gmail's live labels alone, so every device decides the same.
enum RemindDecision {
    struct Message: Equatable, Sendable {
        var id: String
        var internalDate: Int64
        /// The local row id, when the message is known here; it breaks ties between equal dates.
        var mid: Int64?
        /// Label names (system labels by their id, which is their name).
        var labels: Set<String>
        /// nil when the message is not known here: it then counts as someone else's unless Gmail files it as sent.
        var isFromMe: Bool?
        var automated: Bool = false

        var isDraft: Bool { labels.contains("DRAFT") }
        /// The user's own message: known here as theirs, or carrying Gmail's SENT label (a reply sent from another
        /// device that has not synced here yet).
        var isMine: Bool { isFromMe == true || labels.contains("SENT") }
        var isVisible: Bool { !isDraft && !labels.contains("TRASH") && !labels.contains("SPAM") }
    }

    enum Action: Equatable, Sendable {
        case nothing
        /// Plain reminder, someone replied before the time: Gmail already brought it back; the reminder stays.
        case returnedEarly
        case fire(remove: [String], messageIDs: [String])
        /// "Only if no one replies" got a reply: the reminder ends without the "Reminder" marker. INBOX is never added:
        /// Gmail already put the reply in the Inbox, and if it is not there now the user (or a filter) moved it.
        case cancel(remove: [String], messageIDs: [String])
        /// Gmail put only automated (or the user's own) newer messages in the Inbox: take them out again.
        case rehide(messageIDs: [String])
        /// Moved to the Inbox outside OpenHuman: the reminder ends, nothing else changes.
        case cancelledElsewhere(remove: [String], messageIDs: [String])
        case normalize(keep: String, remove: [String], messageIDs: [String])
    }

    static func isNewer(_ m: Message, than anchor: Message) -> Bool {
        if m.internalDate != anchor.internalDate { return m.internalDate > anchor.internalDate }
        switch (m.mid, anchor.mid) {
        case let (a?, b?): return a > b
        case (nil, _): return m.id != anchor.id
        case (_, nil): return false
        }
    }

    /// The newest non-draft message carrying the stamp: the stamp is set on the messages visible at set time, so
    /// later mail never carries it and every device finds the same anchor.
    static func anchor(for stamp: String, in messages: [Message]) -> Message? {
        var best: Message?
        for m in messages where !m.isDraft && m.labels.contains(stamp) {
            if let b = best, !isNewer(m, than: b) { continue }
            best = m
        }
        return best
    }

    static func stampNames(in messages: [Message]) -> [String] {
        var names = Set<String>()
        for m in messages where !m.isDraft {
            for name in m.labels {
                switch ScheduleLabel.parse(name) {
                case let .schedule(label) where label.isReminder: names.insert(name)
                case .malformed(.reminder), .malformed(.snoozed): names.insert(name)
                default: break
                }
            }
        }
        return names.sorted()
    }

    static func decide(stamp: ScheduleLabel, messages: [Message], now: Date) -> Action {
        let name = stamp.name
        guard let anchor = anchor(for: name, in: messages) else { return .nothing }
        let visible = messages.filter(\.isVisible)
        let stamps = stampNames(in: messages)
        let carriers = visible.filter { !$0.labels.isDisjoint(with: stamps) }.map(\.id)
        let newer = visible.filter { isNewer($0, than: anchor) }
        let replies = newer.filter { !$0.isMine && !$0.automated }
        let due = !stamp.isSomeday && stamp.due <= now

        if !replies.isEmpty, stamp.condition == .ifNoReply {
            return .cancel(remove: stamps, messageIDs: carriers)
        }
        if due {
            return .fire(remove: stamps, messageIDs: visible.map(\.id))
        }
        if !replies.isEmpty { return .returnedEarly }
        let inInbox = visible.filter { $0.labels.contains("INBOX") }
        if !inInbox.isEmpty {
            if inInbox.allSatisfy({ isNewer($0, than: anchor) }) {
                return .rehide(messageIDs: inInbox.map(\.id))
            }
            return .cancelledElsewhere(remove: stamps, messageIDs: carriers)
        }
        let others = stamps.filter { $0 != name }
        if !others.isEmpty { return .normalize(keep: name, remove: others, messageIDs: carriers) }
        return .nothing
    }
}
