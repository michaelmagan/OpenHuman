import Foundation
import GRDB
import OpenHumanCore

enum SnoozeMutations {
    static let marker = OHGmailLabels.reminder
    static let legacyMarker = OHGmailLabels.snoozed
    static let scheduleLabelLimit = 8_000

    struct ThreadState {
        var ref: ThreadRef
        var targets: [OpTarget]
        var stampKeys: Set<String>
        var pendingStampNames: Set<String>
        var malformedKeys: Set<String>
        var hasMarker: Bool
        var legacyMarkerKeys: Set<String> = []
        var returnedKeys: Set<String> = []
        var inInbox: Bool
        var cache: Previous = .notSnoozed
        var localReminder: ReminderMutations.Active?

        var isSnoozed: Bool {
            cache != .notSnoozed || !stampKeys.isEmpty || !pendingStampNames.isEmpty || !malformedKeys.isEmpty || hasMarker
                || !legacyMarkerKeys.isEmpty || localReminder != nil
        }
    }

    enum Previous: Equatable {
        case notSnoozed, active(wakeAt: Int64, condition: ScheduleLabel.Condition), malformed

        static func common(_ list: [Previous]) -> (wakeAt: Int64, condition: ScheduleLabel.Condition)? {
            guard case let .active(wake, condition)? = list.first,
                  list.allSatisfy({ $0 == .active(wakeAt: wake, condition: condition) }) else { return nil }
            return (wake, condition)
        }
    }

    static func load(_ ref: ThreadRef, index: LabelIndex, in db: Database) throws -> ThreadState? {
        guard let thread = try Row.fetchOne(db, sql: """
            SELECT in_inbox FROM threads WHERE tid = ? AND account_id = ? AND gmail_thread_id = ?
            """, arguments: [ref.rowID.rawValue, ref.accountID.rawValue, ref.gmailThreadID.rawValue]) else { return nil }
        let account = ref.accountID.rawValue
        let targets = try Targets.select(account: account, tids: [ref.rowID.rawValue], scope: .visible, in: db)
        let pending = try LabelOverlay.pendingNames(mids: targets.map(\.mid), account: account,
                                                    knownNames: index.keyByName, in: db)
        var state = ThreadState(ref: ref, targets: targets, stampKeys: [], pendingStampNames: [], malformedKeys: [],
                                hasMarker: false, inInbox: thread["in_inbox"])
        for t in targets {
            for key in t.labels {
                guard let name = index.name(of: key) else { continue }
                classify(name, key: key, into: &state)
            }
            for name in pending[t.mid] ?? [] { classify(name, key: nil, into: &state) }
        }
        if let r = try Row.fetchOne(db, sql: "SELECT status, wake_at, label_name FROM snoozes WHERE tid = ?",
                                    arguments: [ref.rowID.rawValue]) {
            let wake: Int64? = r["wake_at"]
            let cached = Self.condition(ofLabel: r["label_name"] as String?)
            state.cache = (r["status"] as String) == "active"
                ? wake.map { .active(wakeAt: $0, condition: cached) } ?? .malformed : .malformed
        }
        state.localReminder = try ReminderMutations.active(tid: ref.rowID.rawValue, in: db)
        if state.cache == .notSnoozed, let local = state.localReminder {
            state.cache = .active(wakeAt: local.dueAt, condition: local.condition == .ifNoReply ? .ifNoReply : .always)
        }
        return state
    }

    static func condition(ofLabel name: String?) -> ScheduleLabel.Condition {
        guard let name, case let .schedule(label) = ScheduleLabel.parse(name) else { return .always }
        return label.condition
    }

    private static func classify(_ name: String, key: String?, into state: inout ThreadState) {
        switch ScheduleLabel.parse(name) {
        case let .schedule(label) where label.isReminder:
            if let key { state.stampKeys.insert(key) } else { state.pendingStampNames.insert(name) }
        case .marker(.reminder):
            state.hasMarker = true
        case .marker(.snoozed):
            if let key { state.legacyMarkerKeys.insert(key) }
        case .malformed(.reminder), .malformed(.snoozed):
            if let key { state.malformedKeys.insert(key) }
        case .returned:
            if let key { state.returnedKeys.insert(key) }
        default:
            break
        }
    }

    static func snooze(_ refs: [ThreadRef], until: Date, origin: OperationOrigin, in db: Database) throws -> ActionReceipt {
        try remind(refs, at: until, condition: .always, origin: origin, in: db)
    }

    static func label(at: Date, condition: ScheduleLabel.Condition) -> ScheduleLabel {
        if ScheduleLabel.isSomedayDate(at) { return ScheduleLabel.someday() }
        return ScheduleLabel(kind: .reminder, due: at, condition: condition)
    }

    static func remind(_ refs: [ThreadRef], at: Date, condition: ScheduleLabel.Condition, origin: OperationOrigin,
                       in db: Database) throws -> ActionReceipt {
        let stamp = label(at: at, condition: condition).name
        var ops: [OperationID] = []
        var previous: [Previous] = []
        var acted: [ThreadRef] = []
        var anyInInbox = false
        var exact = ExactUndo()
        var mids = Set<Int64>(), tids = Set<Int64>()

        for (account, accountTids) in try MailStore.byAccount(refs, in: db) {
            try MailStore.requireWritableAccount(account, in: db)
            let a = account.rawValue
            var index = try LabelIndex.load(account: a, in: db)
            let accountRefs = refs.filter { $0.accountID == account && accountTids.contains($0.rowID.rawValue) }
            var states = try unique(accountRefs).compactMap { try load($0, index: index, in: db) }
            func alreadyThere(_ s: ThreadState) -> Bool {
                let names = Set(s.stampKeys.compactMap(index.name(of:))).union(s.pendingStampNames)
                return names == [stamp] && s.malformedKeys.isEmpty && s.hasMarker && s.legacyMarkerKeys.isEmpty
                    && s.returnedKeys.isEmpty && !s.inInbox && s.localReminder == nil
            }
            states = states.filter { !$0.targets.isEmpty && !alreadyThere($0) }
            guard !states.isEmpty else { continue }
            for s in states {
                acted.append(s.ref)
                previous.append(s.cache)
                if s.inInbox { anyInInbox = true }
            }
            let before = try namesBefore(states, index: index, account: a, in: db)
            let stateTids = states.map(\.ref.rowID.rawValue)
            try ReminderMutations.retireLocal(tids: stateTids, account: a, in: db)
            let cancelled = try cancelPendingSchedulerOps(tids: stateTids, in: db)
            tids.formUnion(cancelled.tids); mids.formUnion(cancelled.mids)
            let held = states.filter { !$0.pendingStampNames.subtracting([stamp]).isEmpty }
            if !held.isEmpty || !cancelled.mids.isEmpty {
                let touched = try detachPendingStamps(mids: held.flatMap { $0.targets.map(\.mid) }, keeping: stamp, in: db)
                try LabelOverlay.recompute(mids: touched.mids.union(cancelled.mids), in: db)
                try ThreadAggregator.refresh(tids: touched.tids.union(cancelled.tids), in: db)
                index = try LabelIndex.load(account: a, in: db)
                states = try states.compactMap { try load($0.ref, index: index, in: db) }
            }

            let markerKey = index.keyByName[marker], stampKey = index.keyByName[stamp]
            let add = [markerKey, stampKey].compactMap { $0 }
            let addNames = [markerKey == nil ? marker : nil, stampKey == nil ? stamp : nil].compactMap { $0 }
            if stampKey == nil { try checkBudget(account: a, in: db) }
            var dependsOn: Int64?
            for name in addNames {
                let (id, inserted) = try ensureCreateLabel(name, account: a, origin: origin, after: dependsOn, in: db)
                if inserted { ops.append(OperationID(rawValue: id)) }
                dependsOn = id
            }
            var remove: Set<String> = ["INBOX"]
            for s in states {
                remove.formUnion(s.stampKeys); remove.formUnion(s.malformedKeys)
                remove.formUnion(s.legacyMarkerKeys); remove.formUnion(s.returnedKeys)
            }
            if let stampKey { remove.remove(stampKey) }
            let targets = states.flatMap(\.targets)
            let current = try undoNames(targets, index: index, account: a, in: db)
            let removed = Set(remove.compactMap { $0 == "INBOX" ? $0 : index.name(of: $0) })
            for t in targets {
                let after = (current[t.mid] ?? []).subtracting(removed).union([marker, stamp])
                exact.note(account, t.gmailID, before: before[t.mid] ?? [], after: after)
            }
            let op = try OpWriter.modifyLabels(account: a, targets: targets, add: add, remove: remove.sorted(),
                                               addNames: addNames, origin: origin, dependsOn: dependsOn, in: db)
            ops.append(OperationID(rawValue: op))
            for t in targets { mids.insert(t.mid); tids.insert(t.tid) }
        }
        try LabelOverlay.recompute(mids: mids, in: db)
        try ThreadAggregator.refresh(tids: tids, in: db)
        guard !ops.isEmpty else { return ActionReceipt(operationIDs: []) }
        let undo: MailAction?
        let fresh = previous.allSatisfy({ $0 == .notSnoozed })
        if fresh {
            undo = .unsnooze(acted)
        } else {
            undo = Previous.common(previous).flatMap { restore(acted, wakeAt: $0.wakeAt, condition: $0.condition) }
        }
        // Why: the exact edits undo each message on its own, so a batch with different earlier reminders can be undone
        let edits = exact.edits
        if validEdits(edits) {
            return ActionReceipt(operationIDs: ops, undo: undo ?? .clearSnooze(acted), exactUndo: .modifyMessages(edits))
        }
        return ActionReceipt(operationIDs: ops, undo: undo, exactUndo: fresh && !anyInInbox ? .clearSnooze(acted) : nil)
    }

    static func isMalformed(_ name: String) -> Bool {
        if case .malformed = ScheduleLabel.parse(name) { return true }
        return false
    }

    /// The action that sets these reminders back. A condition only travels on a single thread's reminder action.
    static func restore(_ refs: [ThreadRef], wakeAt: Int64, condition: ScheduleLabel.Condition) -> MailAction? {
        let due = MailStore.storeDate(millis: wakeAt)
        switch condition {
        case .always: return .snooze(refs, until: due)
        case .ifNoReply: return refs.count == 1 ? .setReminder(refs[0], dueAt: due, condition: .ifNoReply) : nil
        }
    }

    static func unsnooze(_ refs: [ThreadRef], toInbox: Bool = true, origin: OperationOrigin,
                         in db: Database) throws -> ActionReceipt {
        var ops: [OperationID] = []
        var previous: [Previous] = []
        var acted: [ThreadRef] = []
        var mids = Set<Int64>(), tids = Set<Int64>()
        var exact = ExactUndo()
        let markUnread = toInbox ? try MailStore.snoozeMarkUnread(in: db) : false
        let now = nowMillis()

        for (account, accountTids) in try MailStore.byAccount(refs, in: db) {
            try MailStore.requireWritableAccount(account, in: db)
            let a = account.rawValue
            var index = try LabelIndex.load(account: a, in: db)
            let accountRefs = refs.filter { $0.accountID == account && accountTids.contains($0.rowID.rawValue) }
            var states = try unique(accountRefs).compactMap { try load($0, index: index, in: db) }
                .filter { $0.isSnoozed && !$0.targets.isEmpty }
            guard !states.isEmpty else { continue }
            for s in states {
                acted.append(s.ref)
                previous.append(s.cache)
            }
            // Why: a local reminder not yet moved to labels has nothing in Gmail for a cancelled op to bring back; undo
            // puts it back as the label reminder it migrates to
            let before = try namesBefore(states, index: index, account: a, in: db)
            let stateTids = states.map(\.ref.rowID.rawValue)
            try ReminderMutations.retireLocal(tids: stateTids, account: a, in: db)
            // Why: a queued return already brings the thread back to the Inbox, as this change does
            let cancelled = try cancelPendingSchedulerOps(tids: stateTids, keepingReturns: toInbox, in: db)
            tids.formUnion(cancelled.tids); mids.formUnion(cancelled.mids)
            if states.contains(where: { !$0.pendingStampNames.isEmpty }) || !cancelled.mids.isEmpty {
                let touched = try detachPendingStamps(mids: states.flatMap { $0.targets.map(\.mid) }, keeping: nil, in: db)
                try LabelOverlay.recompute(mids: touched.mids.union(cancelled.mids), in: db)
                try ThreadAggregator.refresh(tids: touched.tids.union(cancelled.tids), in: db)
                for t in touched.tids { tids.insert(t) }
                index = try LabelIndex.load(account: a, in: db)
                states = try states.compactMap { try load($0.ref, index: index, in: db) }.filter(\.isSnoozed)
            }
            guard !states.isEmpty else { continue }
            var remove = Set<String>()
            for name in [marker, legacyMarker] { if let key = index.keyByName[name] { remove.insert(key) } }
            for s in states {
                remove.formUnion(s.stampKeys); remove.formUnion(s.malformedKeys)
                remove.formUnion(s.legacyMarkerKeys); remove.formUnion(s.returnedKeys)
            }
            let add = !toInbox ? [] : markUnread ? ["INBOX", "UNREAD"] : ["INBOX"]
            let targets = states.flatMap(\.targets)
            let current = try undoNames(targets, index: index, account: a, in: db)
            let removed = Set(remove.compactMap { index.name(of: $0) })
            for t in targets {
                var after = (current[t.mid] ?? []).subtracting(removed)
                if toInbox { after.insert("INBOX") }
                exact.note(account, t.gmailID, before: before[t.mid] ?? [], after: after)
            }
            let labelled = targets.contains { !$0.labels.isDisjoint(with: remove) }
            guard labelled || !states.allSatisfy({ $0.inInbox || !toInbox }) else {
                for t in targets { tids.insert(t.tid) }
                continue
            }
            let op = try OpWriter.modifyLabels(account: a, targets: targets, add: add, remove: remove.sorted(),
                                               origin: origin, in: db)
            ops.append(OperationID(rawValue: op))
            if toInbox { try MailStore.boost(tids: Set(targets.map(\.tid)), at: now, in: db) }
            for t in targets { mids.insert(t.mid); tids.insert(t.tid) }
        }
        try LabelOverlay.recompute(mids: mids, in: db)
        try ThreadAggregator.refresh(tids: tids, in: db)
        guard !acted.isEmpty else { return ActionReceipt(operationIDs: []) }
        let undo = Previous.common(previous).flatMap { restore(acted, wakeAt: $0.wakeAt, condition: $0.condition) }
        // Why: one restore action cannot carry several if-no-reply reminders or mixed conditions; the exact edits can.
        // An unreadable stamp is never put back.
        let edits = exact.edits.filter { !$0.add.contains { isMalformed($0.rawValue) } }
        if validEdits(edits) {
            return ActionReceipt(operationIDs: ops, undo: undo ?? tag(acted, labels: edits.flatMap(\.add)),
                                 exactUndo: .modifyMessages(edits))
        }
        if ops.isEmpty && undo == nil { return ActionReceipt(operationIDs: []) }
        return ActionReceipt(operationIDs: ops, undo: undo)
    }

    /// Why: a reminder set or cancelled here replaces whatever the scheduler decided before; a queued wake, return,
    /// cancel or re-hide for the old reminder must not reach Gmail after it.
    static func cancelPendingSchedulerOps(tids: [Int64], keepingReturns: Bool = false,
                                          in db: Database) throws -> (mids: Set<Int64>, tids: Set<Int64>) {
        guard !tids.isEmpty else { return ([], []) }
        let rows = try Row.fetchAll(db, sql: """
            SELECT DISTINCT o.op_id, o.account_id, o.payload_json, o.depends_on FROM pending_operations o
            JOIN pending_op_messages pom ON pom.op_id = o.op_id
            JOIN messages m ON m.mid = pom.mid
            WHERE m.tid IN (SELECT value FROM json_each(?)) AND o.kind = 'modify_labels' AND o.status = 'pending'
              AND o.origin = 'scheduler' AND o.claimed_at IS NULL
            ORDER BY o.op_id
            """, arguments: [SQLJSON.int64Array(tids)])
        var touchedMids = Set<Int64>(), touchedTids = Set<Int64>()
        var indexes: [Int64: LabelIndex] = [:]
        for row in rows {
            let id: Int64 = row["op_id"], account: Int64 = row["account_id"]
            guard case let .modifyLabels(_, add, remove, names) = try OperationPayloadCodec.decode(
                kind: .modifyLabels, json: row["payload_json"]) else { continue }
            if indexes[account] == nil { indexes[account] = try LabelIndex.load(account: account, in: db) }
            let index = indexes[account]!
            guard isReminderSchedulerOp(add: add.map(\.rawValue), remove: remove.map(\.rawValue), names: names,
                                        name: index.name(of:)) else { continue }
            if keepingReturns, add.contains(where: { $0.rawValue == "INBOX" }) { continue }
            for linked in try MailStore.linkedMessages(op: id, in: db) {
                touchedMids.insert(linked.mid); touchedTids.insert(linked.tid)
            }
            try db.execute(sql: """
                UPDATE pending_operations SET status = 'cancelled', last_error_code = 'superseded',
                    last_error_message = 'replaced by a newer reminder change', updated_at = ?
                WHERE op_id = ?
                """, arguments: [nowMillis(), id])
            try db.execute(sql: "DELETE FROM pending_op_messages WHERE op_id = ?", arguments: [id])
            if let create: Int64 = row["depends_on"] { _ = try MailStore.cancelUnneededCreateLabel(create, in: db) }
        }
        return (touchedMids, touchedTids)
    }

    /// A scheduler label change that belongs to a reminder: it adds or removes a reminder label, re-hides messages
    /// (removes INBOX only), or returns the thread (adds INBOX, and UNREAD, only).
    static func isReminderSchedulerOp(add: [String], remove: [String], names: [String],
                                      name: (String) -> String?) -> Bool {
        let touchesFamily = (add + remove).contains { key in name(key).map(ScheduleLabel.isReminderFamily) ?? false }
            || names.contains(where: ScheduleLabel.isReminderFamily)
        if touchesFamily { return true }
        if names.isEmpty, add.isEmpty, remove == ["INBOX"] { return true }
        return names.isEmpty && remove.isEmpty && !add.isEmpty && Set(add).isSubset(of: ["INBOX", "UNREAD"])
    }

    static func ensureCreateLabel(_ name: String, account: Int64, origin: OperationOrigin, after: Int64?,
                                  in db: Database) throws -> (id: Int64, inserted: Bool) {
        for row in try Row.fetchAll(db, sql: """
            SELECT op_id, payload_json FROM pending_operations
            WHERE account_id = ? AND kind = 'create_label' AND status IN ('pending', 'in_flight') ORDER BY op_id
            """, arguments: [account]) {
            if case let .createLabel(existing) = try OperationPayloadCodec.decode(kind: .createLabel, json: row["payload_json"]),
               existing == name {
                return (row["op_id"], false)
            }
        }
        let id = try OpWriter.insert(account: account, payload: .createLabel(name: name), origin: origin, coalesceKey: nil,
                                     dependsOn: after, in: db)
        return (id, true)
    }

    static func checkBudget(account: Int64, in db: Database) throws {
        var count = 0
        for name in try String.fetchAll(db, sql: """
            SELECT name FROM labels WHERE account_id = ? AND name LIKE 'OpenHuman/%'
            """, arguments: [account]) {
            if case .schedule = ScheduleLabel.parse(name) { count += 1 }
        }
        for row in try Row.fetchAll(db, sql: """
            SELECT payload_json FROM pending_operations
            WHERE account_id = ? AND kind = 'create_label' AND status IN ('pending', 'in_flight')
            """, arguments: [account]) {
            if case let .createLabel(name) = try OperationPayloadCodec.decode(kind: .createLabel, json: row["payload_json"]),
               case .schedule = ScheduleLabel.parse(name) { count += 1 }
        }
        if count >= scheduleLabelLimit { throw StoreError.limitExceeded("labels") }
    }

    static func detachPendingStamps(mids: [Int64], keeping: String?, in db: Database) throws -> (mids: Set<Int64>, tids: Set<Int64>) {
        guard !mids.isEmpty else { return ([], []) }
        var touchedMids = Set<Int64>(), touchedTids = Set<Int64>()
        let wanted = Set(mids)
        let marks = Array(repeating: "?", count: wanted.count).joined(separator: ", ")
        let ops = try Row.fetchAll(db, sql: """
            SELECT DISTINCT o.op_id, o.payload_json, o.depends_on FROM pending_operations o
            JOIN pending_op_messages pom ON pom.op_id = o.op_id
            WHERE pom.mid IN (\(marks)) AND o.kind = 'modify_labels' AND o.status = 'pending' AND o.attempts = 0
              AND instr(o.payload_json, '"addNames"') > 0
            ORDER BY o.op_id
            """, arguments: StatementArguments(Array(wanted)))
        for op in ops {
            let id: Int64 = op["op_id"]
            guard case let .modifyLabels(ids, add, remove, names) = try OperationPayloadCodec.decode(
                kind: .modifyLabels, json: op["payload_json"]) else { continue }
            let holdsStamp = names.contains { name in
                if case let .schedule(l) = ScheduleLabel.parse(name), l.isReminder, name != keeping { return true }
                return false
            }
            guard holdsStamp else { continue }
            let linked = try MailStore.linkedMessages(op: id, in: db)
            let detached = linked.filter { wanted.contains($0.mid) }
            guard !detached.isEmpty else { continue }
            let gone = Set(try detached.compactMap { d in
                try String.fetchOne(db, sql: "SELECT gmail_message_id FROM messages WHERE mid = ?", arguments: [d.mid])
            })
            for d in detached {
                try db.execute(sql: "DELETE FROM pending_op_messages WHERE op_id = ? AND mid = ?", arguments: [id, d.mid])
                touchedMids.insert(d.mid); touchedTids.insert(d.tid)
            }
            let left = ids.filter { !gone.contains($0.rawValue) }
            if left.isEmpty || linked.count == detached.count {
                try db.execute(sql: """
                    UPDATE pending_operations SET status = 'cancelled', last_error_code = 'superseded',
                        last_error_message = 'replaced by a newer snooze change', updated_at = ?
                    WHERE op_id = ?
                    """, arguments: [nowMillis(), id])
                try db.execute(sql: "DELETE FROM pending_op_messages WHERE op_id = ?", arguments: [id])
                if let create: Int64 = op["depends_on"] { _ = try MailStore.cancelUnneededCreateLabel(create, in: db) }
            } else {
                try db.execute(sql: "UPDATE pending_operations SET payload_json = ?, updated_at = ? WHERE op_id = ?",
                               arguments: [OperationPayloadCodec.encode(.modifyLabels(ids: left, add: add, remove: remove,
                                                                                      addNames: names)),
                                           nowMillis(), id])
            }
        }
        return (touchedMids, touchedTids)
    }

    private static func unique(_ refs: [ThreadRef]) -> [ThreadRef] {
        var seen = Set<Int64>()
        return refs.filter { seen.insert($0.rowID.rawValue).inserted }
    }
}
