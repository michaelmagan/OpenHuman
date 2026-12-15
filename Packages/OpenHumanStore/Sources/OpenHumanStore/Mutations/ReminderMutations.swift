import Foundation
import GRDB
import OpenHumanCore

/// Reminders live in Gmail as labels (`OpenHuman/Reminder/<due>` and `OpenHuman/ReminderIfNoReply/<due>-<set>`), so every
/// install of the account sees the same ones. The `reminders` table is a cache derived from those labels
/// (`ReminderCache`); the commands here only change labels.
enum ReminderMutations {
    static let kinds: Set<ScheduleLabel.Kind> = [.reminder, .reminderIfNoReply]

    struct Active {
        var id: String
        var dueAt: Int64
        var condition: ReminderCondition
    }

    struct LabelState {
        var targets: [OpTarget]
        var stampKeys: Set<String> = []
        var malformedKeys: Set<String> = []
        var pendingNames: Set<String> = []

        var removable: Set<String> { stampKeys.union(malformedKeys) }
    }

    static func active(tid: Int64, in db: Database) throws -> Active? {
        try Row.fetchOne(db, sql: "SELECT reminder_id, due_at, condition FROM reminders WHERE tid = ? AND state = 'active'",
                         arguments: [tid]).map {
            Active(id: $0["reminder_id"], dueAt: $0["due_at"], condition: ReminderCondition(rawValue: $0["condition"]) ?? .always)
        }
    }

    static func makeLabel(dueAt: Date, condition: ReminderCondition, setAt: Date) -> ScheduleLabel {
        condition == .always ? ScheduleLabel(kind: .reminder, due: dueAt)
            : ScheduleLabel(kind: .reminderIfNoReply, due: dueAt, setAt: setAt)
    }

    static func isReminderName(_ name: String) -> Bool {
        switch ScheduleLabel.parse(name) {
        case let .schedule(label): label.kind.isReminder
        case let .marker(kind), let .malformed(kind): kind.isReminder
        case .notOurs: false
        }
    }

    static func loadState(_ ref: ThreadRef, index: LabelIndex, in db: Database) throws -> LabelState {
        let account = ref.accountID.rawValue
        let targets = try Targets.select(account: account, tids: [ref.rowID.rawValue], scope: .visibleElseNonDraft, in: db)
        let pending = try LabelOverlay.pendingNames(mids: targets.map(\.mid), account: account,
                                                    knownNames: index.keyByName, in: db)
        var state = LabelState(targets: targets)
        for t in targets {
            for key in t.labels {
                guard let name = index.name(of: key), isReminderName(name) else { continue }
                if case .schedule = ScheduleLabel.parse(name) { state.stampKeys.insert(key) } else { state.malformedKeys.insert(key) }
            }
            for name in pending[t.mid] ?? [] {
                if case let .schedule(label) = ScheduleLabel.parse(name), label.kind.isReminder { state.pendingNames.insert(name) }
            }
        }
        return state
    }

    static func set(_ ref: ThreadRef, dueAt: Date, condition: ReminderCondition, in db: Database) throws -> ActionReceipt {
        try MailStore.requireWritableAccount(ref.accountID, in: db)
        _ = try MailStore.requireThread(ref, in: db)
        let tid = ref.rowID.rawValue
        let due = MailStore.storeMillis(ScheduleStamp.floorToMinute(dueAt))
        let previous = try active(tid: tid, in: db)
        if let previous, previous.dueAt == due, previous.condition == condition, ReminderIdentity.isDerived(previous.id) {
            return ActionReceipt(operationIDs: [])
        }
        let label = makeLabel(dueAt: dueAt, condition: condition, setAt: MailStore.storeDate(millis: nowMillis()))
        guard let ops = try place(label, ref: ref, origin: .app, in: db) else { return ActionReceipt(operationIDs: []) }
        let undo: MailAction = previous.map {
            .setReminder(ref, dueAt: MailStore.storeDate(millis: $0.dueAt), condition: $0.condition)
        } ?? .cancelReminder(ref)
        return ActionReceipt(operationIDs: ops, undo: undo)
    }

    /// Puts exactly one reminder label on the thread: creates it if the account lacks it, adds it to the thread's
    /// messages and removes any other reminder label. Nil when the thread has no message to carry a label.
    static func place(_ label: ScheduleLabel, ref: ThreadRef, origin: OperationOrigin, in db: Database) throws -> [OperationID]? {
        let account = ref.accountID.rawValue
        let tid = ref.rowID.rawValue
        let stamp = label.name
        var index = try LabelIndex.load(account: account, in: db)
        var state = try loadState(ref, index: index, in: db)
        guard !state.targets.isEmpty else { return nil }

        if let email = try String.fetchOne(db, sql: "SELECT email FROM accounts WHERE account_id = ?", arguments: [account]) {
            let id = ReminderIdentity.id(accountEmail: email, gmailThreadID: ref.gmailThreadID.rawValue, labelName: stamp)
            try db.execute(sql: "DELETE FROM reminders WHERE reminder_id = ? AND state <> 'active'", arguments: [id])
        }
        if !state.pendingNames.subtracting([stamp]).isEmpty {
            let touched = try SnoozeMutations.detachPendingStamps(mids: state.targets.map(\.mid), keeping: stamp, kinds: kinds, in: db)
            try LabelOverlay.recompute(mids: touched.mids, in: db)
            try ThreadAggregator.refresh(tids: touched.tids, in: db)
            index = try LabelIndex.load(account: account, in: db)
            state = try loadState(ref, index: index, in: db)
        }
        let stampKey = index.keyByName[stamp]
        var remove = state.removable
        if let stampKey { remove.remove(stampKey) }
        let carriesIt = stampKey.map { key in state.targets.allSatisfy { $0.labels.contains(key) } }
            ?? (state.pendingNames == [stamp])
        var ops: [OperationID] = []
        if !(carriesIt && remove.isEmpty) {
            var dependsOn: Int64?
            if stampKey == nil {
                try SnoozeMutations.checkBudget(account: account, in: db)
                let (id, inserted) = try SnoozeMutations.ensureCreateLabel(stamp, account: account, origin: origin, after: nil, in: db)
                if inserted { ops.append(OperationID(rawValue: id)) }
                dependsOn = id
            }
            let op = try OpWriter.modifyLabels(account: account, targets: state.targets, add: [stampKey].compactMap { $0 },
                                               remove: remove.sorted(), addNames: stampKey == nil ? [stamp] : [],
                                               origin: origin, dependsOn: dependsOn, in: db)
            ops.append(OperationID(rawValue: op))
        }
        try LabelOverlay.recompute(mids: Set(state.targets.map(\.mid)), in: db)
        try ThreadAggregator.refresh(tids: [tid], in: db)
        return ops
    }

    static func cancel(_ ref: ThreadRef, in db: Database) throws -> ActionReceipt {
        try MailStore.requireWritableAccount(ref.accountID, in: db)
        _ = try MailStore.requireThread(ref, in: db)
        let tid = ref.rowID.rawValue
        guard let previous = try active(tid: tid, in: db) else { return ActionReceipt(operationIDs: []) }
        let ops = try clearLabels(ref, origin: .app, in: db)
        try db.execute(sql: "UPDATE reminders SET state = 'cancelled' WHERE reminder_id = ? AND state = 'active'",
                       arguments: [previous.id])
        try ThreadAggregator.refresh(tids: [tid], in: db)
        return ActionReceipt(operationIDs: ops, undo: .setReminder(ref, dueAt: MailStore.storeDate(millis: previous.dueAt),
                                                                   condition: previous.condition))
    }

    /// The thread's reminder labels, after withdrawing the ones still waiting to be created.
    static func labelsToClear(_ ref: ThreadRef, in db: Database) throws -> LabelState {
        let account = ref.accountID.rawValue
        var index = try LabelIndex.load(account: account, in: db)
        var state = try loadState(ref, index: index, in: db)
        if !state.targets.isEmpty && !state.pendingNames.isEmpty {
            let touched = try SnoozeMutations.detachPendingStamps(mids: state.targets.map(\.mid), keeping: nil, kinds: kinds, in: db)
            try LabelOverlay.recompute(mids: touched.mids, in: db)
            try ThreadAggregator.refresh(tids: touched.tids, in: db)
            index = try LabelIndex.load(account: account, in: db)
            state = try loadState(ref, index: index, in: db)
        }
        return state
    }

    /// Removes every reminder label from the thread.
    static func clearLabels(_ ref: ThreadRef, origin: OperationOrigin, in db: Database) throws -> [OperationID] {
        let state = try labelsToClear(ref, in: db)
        guard !state.targets.isEmpty, !state.removable.isEmpty else { return [] }
        let op = try OpWriter.modifyLabels(account: ref.accountID.rawValue, targets: state.targets, add: [],
                                           remove: state.removable.sorted(), origin: origin, in: db)
        try LabelOverlay.recompute(mids: Set(state.targets.map(\.mid)), in: db)
        return [OperationID(rawValue: op)]
    }

    /// Writes the label for a reminder that so far exists only in this install's table, and gives the row the id every
    /// install derives for it. One transaction: either the label operations and the new id are written, or neither.
    static func migrate(_ row: Row, in db: Database) throws -> Bool {
        let account: Int64 = row["account_id"], tid: Int64 = row["tid"]
        let oldID: String = row["reminder_id"]
        guard !ReminderIdentity.isDerived(oldID),
              let email = try String.fetchOne(db, sql: "SELECT email FROM accounts WHERE account_id = ?", arguments: [account]),
              let thread = try Row.fetchOne(db, sql: "SELECT gmail_thread_id FROM threads WHERE tid = ? AND account_id = ?",
                                            arguments: [tid, account]) else { return false }
        let condition = ReminderCondition(rawValue: row["condition"]) ?? .always
        let label = makeLabel(dueAt: MailStore.storeDate(millis: row["due_at"]), condition: condition,
                          setAt: MailStore.storeDate(millis: row["set_at"]))
        let ref = ThreadRef(accountID: AccountID(account), rowID: ThreadRowID(rawValue: tid),
                            gmailThreadID: GmailThreadID(thread["gmail_thread_id"] as String))
        try MailStore.requireWritableAccount(ref.accountID, in: db)
        guard !(try Targets.select(account: account, tids: [tid], scope: .visibleElseNonDraft, in: db)).isEmpty else { return false }
        let newID = ReminderIdentity.id(accountEmail: email, gmailThreadID: ref.gmailThreadID.rawValue, labelName: label.name)
        try db.execute(sql: "DELETE FROM reminders WHERE reminder_id = ? AND state <> 'active'", arguments: [newID])
        try db.execute(sql: "UPDATE reminders SET reminder_id = ?, due_at = ? WHERE reminder_id = ?",
                       arguments: [newID, MailStore.storeMillis(label.due), oldID])
        _ = try place(label, ref: ref, origin: .scheduler, in: db)
        return true
    }
}
