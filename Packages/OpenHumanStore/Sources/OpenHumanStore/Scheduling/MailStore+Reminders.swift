import Foundation
import GRDB
import OpenHumanCore

extension MailStore: ReminderStoring {
    public func fireReminder(_ id: String, now: Date, satisfied: Bool) throws -> ActionReceipt? {
        try write { db in
            guard let r = try Row.fetchOne(db, sql: "SELECT * FROM reminders WHERE reminder_id = ?", arguments: [id]),
                  (r["state"] as String) == "active" else { return nil }
            let tid: Int64 = r["tid"], account: Int64 = r["account_id"]
            let ref = ScheduleRows.ref(account: account, tid: tid, gmailThreadID: r["gmail_thread_id"])
            func finish(_ state: String) throws {
                try db.execute(sql: "UPDATE reminders SET state = ? WHERE reminder_id = ?", arguments: [state, id])
            }
            // Finishing a reminder removes its label: that is what tells the other installs it is done.
            func clearLabels() throws {
                _ = try ReminderMutations.clearLabels(ref, origin: .scheduler, in: db)
            }
            let ifNoReply = (r["condition"] as String) == ReminderCondition.ifNoReply.rawValue
            let replied = try ifNoReply && Self.hasReply(tid: tid, account: account, anchor: r["anchor_message_id"], in: db)
            if satisfied || replied {
                try finish("satisfied")
                try clearLabels()
                try ThreadAggregator.refresh(tids: [tid], in: db)
                return nil
            }
            let targets = try Targets.select(account: account, tids: [tid], scope: .visible, in: db)
            guard !targets.isEmpty else {
                try finish("cancelled")
                try clearLabels()
                try ThreadAggregator.refresh(tids: [tid], in: db)
                return nil
            }
            try finish("fired")
            if try Int.fetchOne(db, sql: "SELECT 1 FROM snoozes WHERE tid = ?", arguments: [tid]) != nil {
                try clearLabels()
                try ThreadAggregator.refresh(tids: [tid], in: db)
                return nil
            }
            let t = Self.storeMillis(now)
            let finished = try ReminderMutations.labelsToClear(ref, in: db).removable
            let op = try OpWriter.modifyLabels(account: account, targets: targets, add: ["INBOX"], remove: finished.sorted(),
                                               origin: .scheduler, coalesce: false, notBefore: t, in: db)
            try Self.boost(tids: [tid], at: t, in: db)
            try LabelOverlay.recompute(mids: Set(targets.map(\.mid)), in: db)
            try ThreadAggregator.refresh(tids: [tid], in: db)
            try ReminderReturns.record(account: account, gmailThreadID: r["gmail_thread_id"], at: t, in: db)
            return ActionReceipt(operationIDs: [OperationID(rawValue: op)], undo: nil)
        }
    }

    /// The Gmail label that carries this reminder; nil for one that is still only in this install's table.
    public func reminderLabelName(_ id: String) throws -> String? {
        guard ReminderIdentity.isDerived(id) else { return nil }
        return try read { db in
            guard let r = try Row.fetchOne(db, sql: "SELECT due_at, set_at, condition FROM reminders WHERE reminder_id = ?",
                                           arguments: [id]) else { return nil }
            let condition = ReminderCondition(rawValue: r["condition"]) ?? .always
            return ReminderMutations.makeLabel(dueAt: Self.storeDate(millis: r["due_at"]), condition: condition,
                                               setAt: Self.storeDate(millis: r["set_at"])).name
        }
    }

    /// Another install already finished this reminder (its label is gone in Gmail): drop it here without any effect.
    public func dropReminderFinishedElsewhere(_ id: String) throws {
        try write { db in
            guard let tid = try Int64.fetchOne(db, sql: "SELECT tid FROM reminders WHERE reminder_id = ? AND state = 'active'",
                                               arguments: [id]) else { return }
            try db.execute(sql: "UPDATE reminders SET state = 'cancelled' WHERE reminder_id = ?", arguments: [id])
            try ThreadAggregator.refresh(tids: [tid], in: db)
        }
    }

    /// Writes a label for every reminder that so far exists only in this install's table, so the other installs of the
    /// account see it. Safe to repeat: a reminder that has its label has its derived id and is skipped; each reminder
    /// moves in one transaction. Does nothing on a read-only store or for an account that is not active.
    @discardableResult
    public func migrateLocalReminders(account: AccountID) throws -> Int {
        if readOnly { return 0 }
        let pending = try read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM reminders WHERE account_id = ? AND state = 'active'", arguments: [account.rawValue])
                .filter { !ReminderIdentity.isDerived($0["reminder_id"]) }
        }
        guard !pending.isEmpty else { return 0 }
        var migrated = 0
        for row in pending {
            do {
                let done: Bool = try write { db in try ReminderMutations.migrate(row, in: db) }
                if done { migrated += 1 }
            } catch StoreError.accountNotActive(_) { return migrated }
        }
        return migrated
    }

    /// Removes the reminder labels a thread carries beyond the one its reminder uses (two installs set different
    /// reminders at once). The earliest one wins everywhere, as it does when deriving.
    @discardableResult
    public func normalizeReminderLabels(account: AccountID) throws -> [OperationID] {
        if readOnly { return [] }
        let candidates = try read { db in
            try Row.fetchAll(db, sql: "SELECT tid, gmail_thread_id FROM reminders WHERE account_id = ? AND state = 'active'",
                             arguments: [account.rawValue])
                .map { ScheduleRows.ref(account: account.rawValue, tid: $0["tid"], gmailThreadID: $0["gmail_thread_id"]) }
        }
        var ops: [OperationID] = []
        for ref in candidates {
            ops += try write { db -> [OperationID] in
                guard let current = try ReminderMutations.active(tid: ref.rowID.rawValue, in: db),
                      ReminderIdentity.isDerived(current.id),
                      let r = try Row.fetchOne(db, sql: "SELECT due_at, set_at, condition FROM reminders WHERE reminder_id = ?",
                                               arguments: [current.id]) else { return [] }
                let keep = ReminderMutations.makeLabel(dueAt: Self.storeDate(millis: r["due_at"]), condition: current.condition,
                                                       setAt: Self.storeDate(millis: r["set_at"])).name
                let index = try LabelIndex.load(account: account.rawValue, in: db)
                let state = try ReminderMutations.loadState(ref, index: index, in: db)
                let extra = state.removable.subtracting([index.keyByName[keep]].compactMap { $0 })
                guard !extra.isEmpty, index.keyByName[keep] != nil else { return [] }
                let op = try OpWriter.modifyLabels(account: account.rawValue, targets: state.targets, add: [], remove: extra.sorted(),
                                                   origin: .scheduler, coalesce: false, in: db)
                try LabelOverlay.recompute(mids: Set(state.targets.map(\.mid)), in: db)
                try ThreadAggregator.refresh(tids: [ref.rowID.rawValue], in: db)
                return [OperationID(rawValue: op)]
            }
        }
        return ops
    }

    public func hasReplySince(_ thread: ThreadRef, anchor: GmailMessageID?) throws -> Bool {
        try read { db in
            let stored = try String.fetchOne(db, sql: """
                SELECT anchor_message_id FROM reminders WHERE tid = ? AND state = 'active'
                """, arguments: [thread.rowID.rawValue])
            return try Self.hasReply(tid: thread.rowID.rawValue, account: thread.accountID.rawValue,
                                     anchor: anchor?.rawValue ?? stored, in: db)
        }
    }

    public func activeReminders(account: AccountID?, limit: Int) throws -> [ReminderSummary] {
        try read { db in try ScheduleRows.activeReminders(account: account, limit: limit, in: db) }
    }

    static func hasReply(tid: Int64, account: Int64, anchor: String?, in db: Database) throws -> Bool {
        guard let anchor else {
            return try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM messages WHERE tid = ? AND is_draft = 0 AND in_trash = 0 AND in_spam = 0
                               AND is_from_me = 0)
                """, arguments: [tid]) ?? false
        }
        guard let a = try Row.fetchOne(db, sql: """
            SELECT internal_date, mid FROM messages WHERE account_id = ? AND gmail_message_id = ?
            """, arguments: [account, anchor]) else { return false }
        return try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM messages WHERE tid = ? AND is_draft = 0 AND in_trash = 0 AND in_spam = 0
                           AND is_from_me = 0 AND (internal_date > ? OR (internal_date = ? AND mid > ?)))
            """, arguments: [tid, a["internal_date"] as Int64, a["internal_date"] as Int64, a["mid"] as Int64]) ?? false
    }
}

extension MailStore {
    /// Inserts an active reminder with a random (pre-label) id, as installs made before reminders became labels
    /// have. For tests of the label migration.
    public func insertLegacyReminderForTesting(_ ref: ThreadRef, dueAt: Date, setAt: Date,
                                               condition: ReminderCondition = .always) throws {
        try write { db in
            try db.execute(sql: """
                INSERT INTO reminders (reminder_id, tid, account_id, gmail_thread_id, set_at, due_at, condition, state)
                VALUES (?, ?, ?, ?, ?, ?, ?, 'active')
                """, arguments: [UUID().uuidString, ref.rowID.rawValue, ref.accountID.rawValue, ref.gmailThreadID.rawValue,
                                 Self.storeMillis(setAt), Self.storeMillis(dueAt), condition.rawValue])
        }
    }
}
