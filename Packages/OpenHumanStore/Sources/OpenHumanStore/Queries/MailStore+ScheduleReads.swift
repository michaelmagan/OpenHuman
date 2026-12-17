import Foundation
import GRDB
import OpenHumanCore

private func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }

extension MailStore {
    static func snoozeInfo(tid: Int64, in db: Database) throws -> SnoozeInfo? {
        guard let r = try Row.fetchOne(db.cached("SELECT * FROM snoozes WHERE tid = ?"), arguments: [tid]) else { return nil }
        let wake: Int64? = r["wake_at"]
        return SnoozeInfo(wakeAt: wake.map(date), labelName: r["label_name"], stampLabelCount: r["stamp_label_count"])
    }

    static func reminderInfo(tid: Int64, in db: Database) throws -> ReminderInfo? {
        try Row.fetchOne(db.cached("SELECT * FROM reminders WHERE tid = ? AND state = 'active'"), arguments: [tid])
            .map(reminderInfo)
    }

    static func reminderInfo(_ r: Row) -> ReminderInfo {
        ReminderInfo(id: r["reminder_id"], dueAt: date(r["due_at"]),
                     condition: ReminderCondition(rawValue: r["condition"]) ?? .always)
    }

    /// Every active reminder, earliest first: the reminders kept on this device and the reminders held in Gmail
    /// labels (`OpenHuman/Reminder/...`), so notifications are pre-scheduled for both and withdrawn as soon as a
    /// reminder ends or changes on any device. A thread with a local reminder not yet moved to a label shows only
    /// the local one. Older snooze stamps are left out: they notify when they return.
    static func reminderSummaries(account: AccountID?, limit: Int, in db: Database) throws -> [ReminderSummary] {
        var args: [any DatabaseValueConvertible] = []
        var filter = ""
        if let account { filter = "AND r.account_id = ?"; args.append(account.rawValue) }
        args.append(max(limit, 0))
        let local = try Row.fetchAll(db, sql: """
            SELECT r.*, t.subject FROM reminders r JOIN threads t ON t.tid = r.tid
            WHERE r.state = 'active' \(filter) ORDER BY r.due_at, r.reminder_id LIMIT ?
            """, arguments: StatementArguments(args.map { $0.databaseValue })).map { r in
            ReminderSummary(
                ref: ThreadRef(accountID: AccountID(r["account_id"]), rowID: ThreadRowID(rawValue: r["tid"]),
                               gmailThreadID: GmailThreadID(r["gmail_thread_id"])),
                reminder: reminderInfo(r), subject: r["subject"])
        }
        let labels = try labelReminderSummaries(account: account, limit: limit, in: db)
        guard !labels.isEmpty else { return local }
        let merged = (local + labels).sorted { a, b in
            a.reminder.dueAt != b.reminder.dueAt ? a.reminder.dueAt < b.reminder.dueAt : a.reminder.id < b.reminder.id
        }
        return Array(merged.prefix(max(limit, 0)))
    }

    /// The id of a label reminder: it changes whenever the reminder changes, so a notification for the old time is
    /// withdrawn and one for the new time scheduled.
    static func labelReminderID(_ ref: ThreadRef, labelName: String) -> String {
        "label.\(ref.accountID.rawValue).\(ref.gmailThreadID.rawValue).\(labelName)"
    }

    static func labelReminderSummaries(account: AccountID?, limit: Int, in db: Database) throws -> [ReminderSummary] {
        var args: [any DatabaseValueConvertible] = [ScheduleLabel.markerName(.reminder) + "/%"]
        var filter = ""
        if let account { filter = "AND s.account_id = ?"; args.append(account.rawValue) }
        args.append(max(limit, 0))
        return try Row.fetchAll(db, sql: """
            SELECT s.tid, s.account_id, s.gmail_thread_id, s.wake_at, s.label_name, t.subject
            FROM snoozes s JOIN threads t ON t.tid = s.tid
            WHERE s.status = 'active' AND s.wake_at IS NOT NULL AND s.label_name LIKE ? \(filter)
              AND NOT EXISTS (SELECT 1 FROM reminders r WHERE r.tid = s.tid AND r.state = 'active')
            ORDER BY s.wake_at, s.tid LIMIT ?
            """, arguments: StatementArguments(args.map { $0.databaseValue })).compactMap { r in
            let name: String = r["label_name"]
            guard case let .schedule(stamp) = ScheduleLabel.parse(name), stamp.kind == .reminder else { return nil }
            let ref = ThreadRef(accountID: AccountID(r["account_id"]), rowID: ThreadRowID(rawValue: r["tid"]),
                                gmailThreadID: GmailThreadID(r["gmail_thread_id"]))
            let info = ReminderInfo(id: labelReminderID(ref, labelName: name), dueAt: date(r["wake_at"]),
                                    condition: stamp.condition == .ifNoReply ? .ifNoReply : .always)
            return ReminderSummary(ref: ref, reminder: info, subject: r["subject"])
        }
    }
}
