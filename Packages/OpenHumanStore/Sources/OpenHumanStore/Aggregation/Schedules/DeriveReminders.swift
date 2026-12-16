import Foundation
import GRDB
import OpenHumanCore

extension ScheduleDerivation {
    /// The one reminder a thread's labels describe. Several valid reminder labels: the earliest due wins and the
    /// count tells the scheduler the rest need removing.
    struct Reminder: Equatable {
        var labelName: String
        var dueAt: Int64
        var condition: ReminderCondition
        var setAt: Int64?
        var labelCount: Int
    }

    static func deriveReminder(_ messages: [MessageLabels]) -> Reminder? {
        var labels: [String: ScheduleLabel] = [:]
        for message in messages {
            for name in message.names {
                if case let .schedule(label) = ScheduleLabel.parse(name), label.kind.isReminder { labels[name] = label }
            }
        }
        guard let first = labels.values.min() else { return nil }
        return Reminder(labelName: first.name, dueAt: Self.millis(first.due),
                        condition: first.kind == .reminderIfNoReply ? .ifNoReply : .always,
                        setAt: first.setAt.map(Self.millis), labelCount: labels.count)
    }

    private static func millis(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
}

/// Keeps the `reminders` table a cache of the reminder labels on each thread (see `ScheduleDerivation.deriveReminder`).
enum ReminderCache {

    /// Brings the thread's reminder row in line with `derived`.
    ///
    /// - A row whose id was made before labels existed (random, not derived) belongs to this install only and is kept
    ///   until `ReminderLabelMigration` has written its label.
    /// - Rows that already finished (fired, satisfied, cancelled) are never revived by a label that is still visible:
    ///   the label removal that finishes a reminder may not have reached every install yet.
    ///
    /// Returns whether it may have changed the active row, so a caller that read the reminders before this ran knows
    /// to read them again.
    @discardableResult
    static func apply(_ derived: ScheduleDerivation.Reminder?, tid: Int64, account: Int64, gmailThreadID: String,
                      messages: [ThreadAggregator.Message], in db: Database) throws -> Bool {
        let active = try Row.fetchOne(db.cached("SELECT reminder_id FROM reminders WHERE tid = ? AND state = 'active'"),
                                      arguments: [tid]).map { $0["reminder_id"] as String }
        guard let derived else {
            if let active, ReminderIdentity.isDerived(active) {
                try db.cached("UPDATE reminders SET state = 'cancelled' WHERE reminder_id = ?").execute(arguments: [active])
                return true
            }
            return false
        }
        guard let email = try String.fetchOne(db.cached("SELECT email FROM accounts WHERE account_id = ?"),
                                              arguments: [account]) else { return false }
        let id = ReminderIdentity.id(accountEmail: email, gmailThreadID: gmailThreadID, labelName: derived.labelName)
        if let active {
            if active == id {
                try db.cached("""
                    UPDATE reminders SET due_at = ?, condition = ? WHERE reminder_id = ? AND (due_at <> ? OR condition <> ?)
                    """).execute(arguments: [derived.dueAt, derived.condition.rawValue, id, derived.dueAt, derived.condition.rawValue])
                return db.changesCount > 0
            }
            try db.cached("UPDATE reminders SET state = 'cancelled' WHERE reminder_id = ?").execute(arguments: [active])
        }
        if try Bool.fetchOne(db.cached("SELECT EXISTS (SELECT 1 FROM reminders WHERE reminder_id = ?)"),
                             arguments: [id]) == true { return true }
        let setAt = derived.setAt ?? nowMillis()
        try db.cached("""
            INSERT INTO reminders (reminder_id, tid, account_id, gmail_thread_id, set_at, due_at, condition,
                                   anchor_message_id, state)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'active')
            """).execute(arguments: [id, tid, account, gmailThreadID, setAt, derived.dueAt, derived.condition.rawValue,
                                     anchor(derived, messages: messages)])
        return true
    }

    /// The message a reply is measured against. For if-no-reply the latest message that existed by the end of the set
    /// minute (stamps have minute precision, so a message in that same minute counts as before the anchor: this
    /// errs toward not nagging); with no such message, the oldest one.
    static func anchor(_ derived: ScheduleDerivation.Reminder, messages: [ThreadAggregator.Message]) -> String? {
        let candidates = messages.filter { !$0.isDraft && !$0.inTrash && !$0.inSpam }
        let usable = candidates.isEmpty ? messages.filter { !$0.isDraft } : candidates
        guard derived.condition == .ifNoReply, let setAt = derived.setAt else {
            return usable.max { ($0.internalDate, $0.mid) < ($1.internalDate, $1.mid) }?.gmailID
        }
        let cutoff = setAt + 60_000
        let before = usable.filter { $0.internalDate < cutoff }
        return (before.max { ($0.internalDate, $0.mid) < ($1.internalDate, $1.mid) }
            ?? usable.min { ($0.internalDate, $0.mid) < ($1.internalDate, $1.mid) })?.gmailID
    }
}
