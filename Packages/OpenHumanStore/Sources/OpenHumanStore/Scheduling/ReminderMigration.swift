import Foundation
import GRDB
import OpenHumanCore

public struct ReminderMigrationReport: Hashable, Sendable {
    public var queued: Int
    public var confirmed: Int
    public var retired: Int
    public var failed: Int

    // generated-init: Tools/ci/gen-public-inits.py
    public init(
        queued: Int,
        confirmed: Int,
        retired: Int,
        failed: Int
    ) {
        self.queued = queued
        self.confirmed = confirmed
        self.retired = retired
        self.failed = failed
    }
    // end generated-init
}

/// Moves reminders kept only on this Mac (the `reminders` table) into Gmail reminder labels. A local row is retired
/// only once Gmail accepted its label (or a sync shows it there), so a reminder is never lost on the way.
enum ReminderMigration {
    static let journalKey = "reminders.label_migration"
    static let doneKey = "reminders.label_migration.done"
    static let maxAttempts = 3

    enum Status: String, Codable { case queued, confirmed, failed }

    struct Entry: Codable, Equatable {
        var label: String
        var opID: Int64?
        var status: Status
        var attempts: Int
    }

    static func load(account: Int64, in db: Database) throws -> [String: Entry] {
        guard let json = try String.fetchOne(db, sql: "SELECT value_json FROM settings WHERE scope = ? AND key = ?",
                                             arguments: [MailStore.scopeString(.account(AccountID(account))), journalKey])
        else { return [:] }
        return (try? JSONDecoder().decode([String: Entry].self, from: Data(json.utf8))) ?? [:]
    }

    static func save(_ journal: [String: Entry], account: Int64, in db: Database) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let json = String(decoding: try encoder.encode(journal), as: UTF8.self)
        try MailStore.upsertSetting(scope: .account(AccountID(account)), key: journalKey, json: json, in: db)
    }

    static func isDone(account: Int64, in db: Database) throws -> Bool {
        try String.fetchOne(db, sql: "SELECT value_json FROM settings WHERE scope = ? AND key = ?",
                            arguments: [MailStore.scopeString(.account(AccountID(account))), doneKey]) == "true"
    }

    /// Drops the journal entries of local reminders that ended another way and cancels their queued label change.
    static func forget(_ reminderIDs: [String], account: Int64, in db: Database) throws {
        guard !reminderIDs.isEmpty else { return }
        var journal = try load(account: account, in: db)
        var changed = false
        for id in reminderIDs {
            guard let entry = journal.removeValue(forKey: id) else { continue }
            changed = true
            guard entry.status == .queued, let op = entry.opID else { continue }
            try cancelUnclaimed(op, in: db)
        }
        if changed { try save(journal, account: account, in: db) }
    }

    private static func cancelUnclaimed(_ op: Int64, in db: Database) throws {
        let depends = try Int64.fetchOne(db, sql: """
            SELECT depends_on FROM pending_operations WHERE op_id = ? AND status = 'pending' AND claimed_at IS NULL
            """, arguments: [op])
        let exists = try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM pending_operations WHERE op_id = ? AND status = 'pending' AND claimed_at IS NULL)
            """, arguments: [op]) ?? false
        guard exists else { return }
        let linked = try MailStore.linkedMessages(op: op, in: db)
        try db.execute(sql: """
            UPDATE pending_operations SET status = 'cancelled', last_error_code = 'superseded',
                last_error_message = 'the local reminder ended first', updated_at = ?
            WHERE op_id = ?
            """, arguments: [nowMillis(), op])
        try db.execute(sql: "DELETE FROM pending_op_messages WHERE op_id = ?", arguments: [op])
        if let depends { _ = try MailStore.cancelUnneededCreateLabel(depends, in: db) }
        try LabelOverlay.recompute(mids: Set(linked.map(\.mid)), in: db)
        try ThreadAggregator.refresh(tids: Set(linked.map(\.tid)), in: db)
    }

    struct LocalRow {
        var id: String
        var tid: Int64
        var dueAt: Int64
        var condition: ReminderCondition
        var anchor: String?
    }

    static func activeRows(account: Int64, in db: Database) throws -> [LocalRow] {
        try Row.fetchAll(db, sql: """
            SELECT reminder_id, tid, due_at, condition, anchor_message_id FROM reminders
            WHERE account_id = ? AND state = 'active' ORDER BY due_at, reminder_id
            """, arguments: [account]).map {
            LocalRow(id: $0["reminder_id"], tid: $0["tid"], dueAt: $0["due_at"],
                 condition: ReminderCondition(rawValue: $0["condition"]) ?? .always, anchor: $0["anchor_message_id"])
        }
    }

    enum Outcome: Equatable { case waiting, queued, confirmed, retired, failed, skipped }

    /// One reminder, in its own transaction. Safe to run again at any point: the label name is fixed by the reminder,
    /// and an entry already queued is only checked, never queued twice.
    static func step(_ reminderID: String, account: Int64, in db: Database) throws -> Outcome {
        guard let r = try Row.fetchOne(db, sql: """
            SELECT reminder_id, tid, due_at, condition, anchor_message_id, state FROM reminders WHERE reminder_id = ?
            """, arguments: [reminderID]), (r["state"] as String) == "active" else {
            try forget([reminderID], account: account, in: db)
            return .skipped
        }
        let row = LocalRow(id: r["reminder_id"], tid: r["tid"], dueAt: r["due_at"],
                       condition: ReminderCondition(rawValue: r["condition"]) ?? .always, anchor: r["anchor_message_id"])
        var journal = try load(account: account, in: db)
        let label = labelName(row)
        if var entry = journal[row.id] {
            switch entry.status {
            case .confirmed:
                try finish(row, state: "cancelled", in: db)
                return .confirmed
            case .queued:
                let status = try entry.opID.flatMap { op in
                    try String.fetchOne(db, sql: "SELECT status FROM pending_operations WHERE op_id = ?", arguments: [op])
                }
                // Why: a succeeded change means Gmail held the label; another device may already have ended that
                // reminder, so waiting for a sync to show the label could wait forever
                let holds = try status == "succeeded" || serverHolds(entry.label, tid: row.tid, account: account, in: db)
                if holds {
                    entry.status = .confirmed
                    journal[row.id] = entry
                    try save(journal, account: account, in: db)
                    try finish(row, state: "cancelled", in: db)
                    return .confirmed
                }
                if status == "pending" || status == "in_flight" { return .waiting }
                // Why: a failed, cancelled or garbage-collected change is tried again
                entry.status = .failed
                entry.attempts += 1
                entry.opID = nil
                journal[row.id] = entry
                try save(journal, account: account, in: db)
                return .failed
            case .failed:
                if entry.attempts >= maxAttempts { return .failed }
            }
        }

        let targets = try Targets.select(account: account, tids: [row.tid], scope: .visible, in: db)
        guard !targets.isEmpty else {
            try finish(row, state: "cancelled", in: db)
            try forget([row.id], account: account, in: db)
            return .retired
        }
        if row.condition == .ifNoReply, try MailStore.hasReply(tid: row.tid, account: account, anchor: row.anchor, in: db) {
            try finish(row, state: "satisfied", in: db)
            try forget([row.id], account: account, in: db)
            return .retired
        }
        if let existing = try Row.fetchOne(db, sql: """
            SELECT wake_at, label_name FROM snoozes WHERE tid = ? AND status = 'active' AND wake_at IS NOT NULL
            """, arguments: [row.tid]), (existing["wake_at"] as Int64) <= row.dueAt,
           try (existing["label_name"] as String?) != label || serverHolds(label, tid: row.tid, account: account, in: db) {
            // Why: the earlier time wins, and Gmail already holds it. This reminder's own stamp, left on the messages
            // by a change Gmail never accepted, does not count, or the reminder would be lost
            journal[row.id] = Entry(label: label, opID: nil, status: .confirmed, attempts: journal[row.id]?.attempts ?? 0)
            try save(journal, account: account, in: db)
            try finish(row, state: "cancelled", in: db)
            return .confirmed
        }

        let op = try enqueue(row, label: label, targets: targets, account: account, in: db)
        journal[row.id] = Entry(label: label, opID: op, status: .queued, attempts: journal[row.id]?.attempts ?? 0)
        try save(journal, account: account, in: db)
        return .queued
    }

    static func labelName(_ row: LocalRow) -> String {
        let due = MailStore.storeDate(millis: row.dueAt)
        return SnoozeMutations.label(at: due, condition: row.condition == .ifNoReply ? .ifNoReply : .always).name
    }

    static func serverHolds(_ label: String, tid: Int64, account: Int64, in db: Database) throws -> Bool {
        guard let key = try String.fetchOne(db, sql: "SELECT key FROM labels WHERE account_id = ? AND name = ?",
                                            arguments: [account, label]) else { return false }
        for stored in try String.fetchAll(db, sql: "SELECT server_label_ids FROM messages WHERE tid = ?", arguments: [tid]) {
            if stored.split(separator: ",").contains(where: { $0 == key }) { return true }
        }
        return false
    }

    private static func finish(_ row: LocalRow, state: String, in db: Database) throws {
        try db.execute(sql: "UPDATE reminders SET state = ? WHERE reminder_id = ? AND state = 'active'",
                       arguments: [state, row.id])
        try ThreadAggregator.refresh(tids: [row.tid], in: db)
    }

    /// The same label change a user's "Remind me" makes, but leaving the local row in place until Gmail confirms.
    /// "Only if no one replies" labels only the messages up to the anchor, so a reply after it stays newer.
    private static func enqueue(_ row: LocalRow, label: String, targets all: [OpTarget], account: Int64,
                                in db: Database) throws -> Int64 {
        var targets = all
        if row.condition == .ifNoReply, let anchor = row.anchor,
           let a = try Row.fetchOne(db, sql: """
               SELECT internal_date, mid FROM messages WHERE account_id = ? AND gmail_message_id = ?
               """, arguments: [account, anchor]) {
            let date: Int64 = a["internal_date"], mid: Int64 = a["mid"]
            var upTo = Set<Int64>()
            for m in try Row.fetchAll(db, sql: """
                SELECT mid FROM messages WHERE tid = ? AND (internal_date < ? OR (internal_date = ? AND mid <= ?))
                """, arguments: [row.tid, date, date, mid]) { upTo.insert(m["mid"]) }
            let kept = all.filter { upTo.contains($0.mid) }
            if !kept.isEmpty { targets = kept }
        }
        let index = try LabelIndex.load(account: account, in: db)
        let marker = SnoozeMutations.marker
        let markerKey = index.keyByName[marker], stampKey = index.keyByName[label]
        let add = [markerKey, stampKey].compactMap { $0 }
        let addNames = [markerKey == nil ? marker : nil, stampKey == nil ? label : nil].compactMap { $0 }
        if stampKey == nil { try SnoozeMutations.checkBudget(account: account, in: db) }
        var dependsOn: Int64?
        for name in addNames {
            dependsOn = try SnoozeMutations.ensureCreateLabel(name, account: account, origin: .app, after: dependsOn, in: db).id
        }
        var remove: Set<String> = ["INBOX"]
        for t in all {
            for key in t.labels {
                guard key != stampKey, let name = index.name(of: key), ScheduleLabel.isReminderFamily(name),
                      name != marker else { continue }
                remove.insert(key)
            }
        }
        let op = try OpWriter.modifyLabels(account: account, targets: targets, extraIDs: [], add: add,
                                           remove: remove.sorted(), addNames: addNames, origin: .app, coalesce: false,
                                           dependsOn: dependsOn, in: db)
        if targets.count < all.count {
            // Why: the stamp only goes on the messages up to the anchor, but older stamps go from every message
            let rest = all.filter { t in !targets.contains { $0.mid == t.mid } && !t.labels.isDisjoint(with: remove) }
            if !rest.isEmpty {
                _ = try OpWriter.modifyLabels(account: account, targets: rest, add: [], remove: remove.sorted(),
                                              origin: .app, coalesce: false, dependsOn: op, in: db)
            }
        }
        try LabelOverlay.recompute(mids: Set(all.map(\.mid)), in: db)
        try ThreadAggregator.refresh(tids: [row.tid], in: db)
        return op
    }
}

extension MailStore {
    /// One pass of the move from local reminders to Gmail labels for this account. Each reminder is its own
    /// transaction, so an interrupted pass resumes from the journal.
    public func migrateLocalReminders(account: AccountID) throws -> ReminderMigrationReport {
        let a = account.rawValue
        let rows = try read { db in try ReminderMigration.activeRows(account: a, in: db) }
        var report = ReminderMigrationReport(queued: 0, confirmed: 0, retired: 0, failed: 0)
        for row in rows {
            let outcome = try write { db -> ReminderMigration.Outcome in
                try MailStore.requireWritableAccount(account, in: db)
                return try ReminderMigration.step(row.id, account: a, in: db)
            }
            switch outcome {
            case .queued: report.queued += 1
            case .confirmed: report.confirmed += 1
            case .retired: report.retired += 1
            case .failed: report.failed += 1
            case .waiting, .skipped: break
            }
        }
        try write { db in
            let journal = try ReminderMigration.load(account: a, in: db)
            let open = try ReminderMigration.activeRows(account: a, in: db).filter { row in
                guard let entry = journal[row.id] else { return true }
                return !(entry.status == .failed && entry.attempts >= ReminderMigration.maxAttempts)
            }
            let done = open.isEmpty ? "true" : "false"
            try MailStore.upsertSetting(scope: .account(account), key: ReminderMigration.doneKey, json: done, in: db)
        }
        return report
    }

    /// Local reminders that stay on this Mac because moving them to Gmail failed three times.
    public func localOnlyReminderIDs(account: AccountID) throws -> Set<String> {
        try read { db in
            let journal = try ReminderMigration.load(account: account.rawValue, in: db)
            return Set(journal.filter { $0.value.status == .failed && $0.value.attempts >= ReminderMigration.maxAttempts }
                .map(\.key))
        }
    }
}

extension MailStore {
    public func isReminderMigrationDone(account: AccountID) throws -> Bool {
        try read { db in
            let local = try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM reminders WHERE account_id = ? AND state = 'active')
                """, arguments: [account.rawValue]) ?? false
            return try !local || ReminderMigration.isDone(account: account.rawValue, in: db)
        }
    }
}

extension MailStore {
    /// Stores a reminder only on this Mac, the way builds before Gmail reminder labels did. New reminders are labels;
    /// this exists so tests can cover reminders made by those builds and their move to labels.
    public func setLocalReminderForTesting(_ ref: ThreadRef, dueAt: Date, condition: ReminderCondition) throws {
        _ = try write { db in try ReminderMutations.set(ref, dueAt: dueAt, condition: condition, in: db) }
    }
}
