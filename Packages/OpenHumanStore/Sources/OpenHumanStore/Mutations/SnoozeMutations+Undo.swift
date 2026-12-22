import Foundation
import GRDB
import OpenHumanCore

// Why: undo of a reminder reverses only what that reminder changed, message by message, and only while the message
// still shows exactly the reminder labels it left. A move back to the Inbox, a newer reminder or a wake made since,
// here or on another device, is kept. Undo is never a wake: it does not mark anything unread or move a thread up.
// Trash and spam are kept too. The check runs on local state, so a reminder changed elsewhere and not yet synced can
// still lose its marker to an undo; Gmail's modify has no precondition to close that window.
extension SnoozeMutations {
    /// INBOX and the reminder labels: the reminder and legacy snooze markers and stamps, Someday and Returned.
    static func isUndoLabel(_ name: String) -> Bool {
        name == "INBOX" || ScheduleLabel.isReminderFamily(name)
    }

    static func family(_ names: Set<String>) -> Set<String> { names.subtracting(["INBOX"]) }

    /// The INBOX and reminder label names each message shows now, including names a pending op adds before Gmail has
    /// created the label.
    static func undoNames(_ targets: [OpTarget], index: LabelIndex, account: Int64,
                          in db: Database) throws -> [Int64: Set<String>] {
        let pending = try LabelOverlay.pendingNames(mids: targets.map(\.mid), account: account,
                                                    knownNames: index.keyByName, in: db)
        var out: [Int64: Set<String>] = [:]
        for t in targets {
            var names = Set<String>()
            for key in t.labels {
                guard let name = key == "INBOX" ? key : index.name(of: key), isUndoLabel(name) else { continue }
                names.insert(name)
            }
            for name in pending[t.mid] ?? [] where isUndoLabel(name) { names.insert(name) }
            out[t.mid] = names
        }
        return out
    }

    /// The labels each message of these threads had before a reminder change. A local-only reminder, which the change
    /// retires, counts as the label reminder it migrates to, so undo keeps it. A label reminder holds the thread out of
    /// the Inbox; with INBOX kept the scheduler would read it as moved to the Inbox elsewhere and drop it.
    static func namesBefore(_ states: [ThreadState], index: LabelIndex, account: Int64,
                            in db: Database) throws -> [Int64: Set<String>] {
        var names = try undoNames(states.flatMap(\.targets), index: index, account: account, in: db)
        for s in states {
            guard let local = s.localReminder else { continue }
            let stamp = label(at: MailStore.storeDate(millis: local.dueAt),
                              condition: local.condition == .ifNoReply ? .ifNoReply : .always).name
            for t in s.targets where !(names[t.mid] ?? []).contains(where: isStamp) {
                names[t.mid, default: []].formUnion([marker, stamp])
                names[t.mid]?.remove("INBOX")
            }
        }
        return names
    }

    static func isStamp(_ name: String) -> Bool {
        if case let .schedule(label) = ScheduleLabel.parse(name) { return label.isReminder }
        return false
    }

    /// Each edit holds, by name, the INBOX and reminder labels its messages had before the change (`add`) and after it
    /// (`remove`). Names, not keys: Gmail may delete a stamp label after a wake and create it again later.
    struct ExactUndo {
        private struct Group: Hashable {
            var account: AccountID
            var before: [String]
            var after: [String]
        }

        private var order: [Group] = []
        private var ids: [Group: [GmailMessageID]] = [:]

        mutating func note(_ account: AccountID, _ gmailID: String, before: Set<String>, after: Set<String>) {
            guard before != after else { return }
            let group = Group(account: account, before: before.sorted(), after: after.sorted())
            if ids[group] == nil { order.append(group) }
            ids[group, default: []].append(GmailMessageID(gmailID))
        }

        var edits: [MessageLabelEdit] {
            order.map { group in
                MessageLabelEdit(account: group.account, ids: ids[group] ?? [], add: group.before.map { GmailLabelID($0) },
                                 remove: group.after.map { GmailLabelID($0) })
            }
        }
    }

    /// The threads and edits of a reminder receipt's exact undo; nil when the receipt has none.
    static func exactUndo(of receipt: ActionReceipt) -> (refs: [ThreadRef], edits: [MessageLabelEdit])? {
        guard case let .modifyMessages(edits)? = receipt.exactUndo else { return nil }
        switch receipt.undo {
        case let .snooze(refs, _)?, let .unsnooze(refs)?, let .clearSnooze(refs)?: return (refs, edits)
        case let .setReminder(ref, _, _)?, let .cancelReminder(ref)?: return ([ref], edits)
        default: return nil
        }
    }

    static func validEdits(_ edits: [MessageLabelEdit]) -> Bool {
        !edits.isEmpty && edits.allSatisfy { edit in
            let names = (edit.add + edit.remove).map(\.rawValue)
            return names.allSatisfy(isUndoLabel) && names.contains { $0 != "INBOX" }
        }
    }

    /// Reverses a reminder change. Messages are checked before the change's unsent ops are cancelled, so one whose
    /// reminder labels changed since is left alone however far the change got.
    static func undoExact(_ receipt: ActionReceipt, refs: [ThreadRef], edits: [MessageLabelEdit], origin: OperationOrigin,
                          in db: Database) throws -> ActionReceipt? {
        guard validEdits(edits) else { return nil }
        var matching: [[String: Bool]] = []
        var seen = Set<Int64>()
        for edit in edits {
            let a = edit.account.rawValue
            let index = try LabelIndex.load(account: a, in: db)
            let targets = try ThreadActions.messageTargets(account: a, ids: edit.ids, in: db)
            let now = try undoNames(targets, index: index, account: a, in: db)
            let after = Set(edit.remove.map(\.rawValue))
            let left = family(after)
            let restoresStamp = edit.add.contains { isStamp($0.rawValue) }
            var inInbox: [String: Bool] = [:]
            for t in targets where !isTrashOrSpam(t) && family(now[t.mid] ?? []) == left {
                let inbox = (now[t.mid] ?? []).contains("INBOX")
                // Why: a reminder on an Inbox thread reads as woken by mail; a move to the Inbox made since wins
                if inbox && !after.contains("INBOX") && restoresStamp { continue }
                inInbox[t.gmailID] = inbox
            }
            matching.append(inInbox)
            for t in targets { seen.insert(t.tid) }
        }
        let boosts = try sortBoosts(tids: seen, in: db)
        let cancelled = try MailStore.cancelUnsent(receipt.operationIDs, in: db).cancelled
        var ops: [OperationID] = []
        var mids = Set<Int64>(), tids = Set<Int64>()
        for (edit, inInbox) in zip(edits, matching) where !inInbox.isEmpty {
            let touched = try relabel(edit, inInbox: inInbox, origin: origin, in: db)
            ops += touched.ops
            for t in touched.targets { mids.insert(t.mid); tids.insert(t.tid) }
        }
        try LabelOverlay.recompute(mids: mids, in: db)
        try ThreadAggregator.refresh(tids: tids, in: db)
        // Why: the aggregator reads a due reminder leaving for the Inbox as a wake, but undo of an overdue one is not
        let stmt = try db.cached("UPDATE threads SET sort_boost_at = ? WHERE tid = ?")
        for (tid, boost) in boosts { try stmt.execute(arguments: [boost, tid]) }
        guard !ops.isEmpty || !cancelled.isEmpty else { return nil }
        let redo = edits.map { MessageLabelEdit(account: $0.account, ids: $0.ids, add: $0.remove, remove: $0.add) }
        return ActionReceipt(operationIDs: ops, undo: tag(refs, labels: redo.flatMap(\.add)), exactUndo: .modifyMessages(redo))
    }

    /// Trash and spam are left alone: undo never puts INBOX or a reminder on mail the user has since thrown away.
    static func isTrashOrSpam(_ target: OpTarget) -> Bool {
        target.labels.contains("TRASH") || target.labels.contains("SPAM")
    }

    static func sortBoosts(tids: Set<Int64>, in db: Database) throws -> [(tid: Int64, boost: Int64?)] {
        guard !tids.isEmpty else { return [] }
        return try Row.fetchAll(db, sql: """
            SELECT tid, sort_boost_at FROM threads WHERE tid IN (SELECT value FROM json_each(?))
            """, arguments: [SQLJSON.int64Array(Array(tids))]).map { ($0["tid"], $0["sort_boost_at"]) }
    }

    /// The action a receipt names for its undo; the exact edits do the work.
    static func tag(_ refs: [ThreadRef], labels: [GmailLabelID]) -> MailAction {
        for id in labels {
            if case let .schedule(label) = ScheduleLabel.parse(id.rawValue), label.isReminder,
               let action = restore(refs, wakeAt: MailStore.storeMillis(label.due), condition: label.condition) {
                return action
            }
        }
        return .clearSnooze(refs)
    }

    /// Sets these messages' reminder labels to the edit's `add` names. Inbox placement stays as it was when undo began
    /// (`inInbox`, by Gmail message ID), except that a message the change took out of the Inbox goes back in (and one
    /// it put in comes out).
    private static func relabel(_ edit: MessageLabelEdit, inInbox: [String: Bool], origin: OperationOrigin,
                                in db: Database) throws -> (ops: [OperationID], targets: [OpTarget]) {
        let a = edit.account.rawValue
        try MailStore.requireWritableAccount(edit.account, in: db)
        let index = try LabelIndex.load(account: a, in: db)
        let ids = edit.ids.filter { inInbox[$0.rawValue] != nil }
        let targets = try ThreadActions.messageTargets(account: a, ids: ids, in: db).filter { !isTrashOrSpam($0) }
        let now = try undoNames(targets, index: index, account: a, in: db)
        let before = Set(edit.add.map(\.rawValue)), after = Set(edit.remove.map(\.rawValue))
        let wanted = family(before)
        let toInbox = before.contains("INBOX") && !after.contains("INBOX")
        let fromInbox = after.contains("INBOX") && !before.contains("INBOX")

        struct Change: Hashable { var add: [String]; var remove: [String] }
        var order: [Change] = []
        var groups: [Change: [OpTarget]] = [:]
        for t in targets {
            let has = now[t.mid] ?? []
            var add = wanted.subtracting(family(has)), remove = family(has).subtracting(wanted)
            // Why: cancelling the change's unsent op can bring back an INBOX that an earlier, superseded op removed
            let inbox = toInbox || (!fromInbox && inInbox[t.gmailID] == true)
            if inbox && !has.contains("INBOX") { add.insert("INBOX") }
            if !inbox && has.contains("INBOX") { remove.insert("INBOX") }
            guard !add.isEmpty || !remove.isEmpty else { continue }
            let change = Change(add: add.sorted(), remove: remove.sorted())
            if groups[change] == nil { order.append(change) }
            groups[change, default: []].append(t)
        }

        func key(_ name: String) -> String? { name == "INBOX" ? name : index.keyByName[name] }
        var ops: [OperationID] = []
        var touched: [OpTarget] = []
        for change in order {
            let group = groups[change] ?? []
            let addKeys = change.add.compactMap(key)
            let addNames = change.add.filter { key($0) == nil }
            // Why: a name with no label yet is only on a pending op; nothing in Gmail needs removing
            let removeKeys = change.remove.compactMap(key)
            guard !addKeys.isEmpty || !addNames.isEmpty || !removeKeys.isEmpty else { continue }
            if addNames.contains(where: isStamp) { try checkBudget(account: a, in: db) }
            var dependsOn: Int64?
            for name in addNames {
                let (id, inserted) = try ensureCreateLabel(name, account: a, origin: origin, after: dependsOn, in: db)
                if inserted { ops.append(OperationID(rawValue: id)) }
                dependsOn = id
            }
            let op = try OpWriter.modifyLabels(account: a, targets: group, add: addKeys, remove: removeKeys,
                                               addNames: addNames, origin: origin, dependsOn: dependsOn, in: db)
            ops.append(OperationID(rawValue: op))
            touched += group
        }
        return (ops, touched)
    }
}
