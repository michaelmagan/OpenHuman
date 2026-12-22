import Foundation
import GRDB
import OpenHumanCore

enum ThreadActions {
    static func labels(_ refs: [ThreadRef], add: [String], remove: [String], scope: TargetScope, origin: OperationOrigin,
                       undo: MailAction?, in db: Database) throws -> ActionReceipt {
        var ops: [OperationID] = []
        var mids = Set<Int64>(), tids = Set<Int64>()
        var delta = UndoDelta()
        for (account, accountTids) in try MailStore.byAccount(refs, in: db) {
            try MailStore.requireWritableAccount(account, in: db)
            let targets = try Targets.select(account: account.rawValue, tids: accountTids, scope: scope, in: db)
            var remove = remove
            // Why: the "Reminder" marker only means something while the thread is in the Inbox
            if remove.contains("INBOX"), let returned = try returnedKey(account: account.rawValue, in: db),
               targets.contains(where: { $0.labels.contains(returned) }) {
                remove.append(returned)
            }
            guard Targets.wouldChange(targets, add: add, remove: remove) else { continue }
            let op = try OpWriter.modifyLabels(account: account.rawValue, targets: targets, add: add, remove: remove,
                                               origin: origin, in: db)
            ops.append(OperationID(rawValue: op))
            delta.note(account, targets, add: add, remove: remove)
            for t in targets { mids.insert(t.mid); tids.insert(t.tid) }
        }
        try LabelOverlay.recompute(mids: mids, in: db)
        if remove.contains("INBOX") { try clearInboxFromDrafts(tids: tids, in: db) }
        try ThreadAggregator.refresh(tids: tids, in: db)
        return ActionReceipt(operationIDs: ops, undo: ops.isEmpty ? nil : undo,
                             exactUndo: ops.isEmpty ? nil : undo.flatMap { delta.exactUndo(of: $0) })
    }

    static func returnedKey(account: Int64, in db: Database) throws -> String? {
        try String.fetchOne(db.cached("SELECT key FROM labels WHERE account_id = ? AND name = ?"),
                            arguments: [account, OHGmailLabels.reminderReturned])
    }

    static func clearInboxFromDrafts(tids: Set<Int64>, in db: Database) throws {
        guard !tids.isEmpty else { return }
        let sorted = tids.sorted()
        for start in stride(from: 0, to: sorted.count, by: 500) {
            let chunk = sorted[start..<min(start + 500, sorted.count)]
            for r in try Row.fetchAll(db.cached("""
                SELECT mid, label_ids FROM messages WHERE is_draft = 1 AND tid IN (SELECT value FROM json_each(?))
                """), arguments: [SQLJSON.int64Array(chunk)]) {
                var labels = Labels.split(r["label_ids"])
                guard labels.remove("INBOX") != nil else { continue }
                try db.cached("UPDATE messages SET label_ids = ? WHERE mid = ?")
                    .execute(arguments: [Labels.join(labels), r["mid"] as Int64])
            }
        }
    }

    // Gmail's `messages.untrash` does not restore INBOX, so a `modify_labels` op adding INBOX follows the untrash op
    static func trash(_ refs: [ThreadRef], untrash: Bool, origin: OperationOrigin, in db: Database) throws -> ActionReceipt {
        var ops: [OperationID] = []
        var mids = Set<Int64>(), tids = Set<Int64>()
        var delta = UndoDelta()
        for (account, accountTids) in try MailStore.byAccount(refs, in: db) {
            try MailStore.requireWritableAccount(account, in: db)
            let targets = try Targets.select(account: account.rawValue, tids: accountTids,
                                             scope: untrash ? .trashed : .notTrashed, in: db)
            guard !targets.isEmpty else { continue }
            let ids = targets.map { GmailMessageID($0.gmailID) }
            let payload: OperationPayload = untrash ? .untrash(ids: ids) : .trash(ids: ids)
            let op = try OpWriter.insert(account: account.rawValue, payload: payload, origin: origin, coalesceKey: nil, in: db)
            try OpWriter.link(op, mids: targets.map(\.mid), in: db)
            ops.append(OperationID(rawValue: op))
            if untrash {
                let inbox = try OpWriter.modifyLabels(account: account.rawValue, targets: targets, add: ["INBOX"], remove: [],
                                                      origin: origin, dependsOn: op, in: db)
                ops.append(OperationID(rawValue: inbox))
            }
            for t in targets {
                var after = t.labels
                LabelOverlay.apply(payload, to: &after) { _ in nil }
                if untrash { after.insert("INBOX") }
                delta.note(account, t, after: after)
                mids.insert(t.mid); tids.insert(t.tid)
            }
        }
        try LabelOverlay.recompute(mids: mids, in: db)
        try ThreadAggregator.refresh(tids: tids, in: db)
        let undo: MailAction = untrash ? .trash(refs) : .untrash(refs)
        return ActionReceipt(operationIDs: ops, undo: ops.isEmpty ? nil : undo,
                             exactUndo: ops.isEmpty ? nil : .modifyMessages(delta.edits))
    }

    // Restores exact messages: the trash or untrash op runs first and the other labels follow in an op that depends on it
    static func modifyMessages(_ edits: [MessageLabelEdit], origin: OperationOrigin, in db: Database) throws -> ActionReceipt {
        var ops: [OperationID] = []
        var mids = Set<Int64>(), tids = Set<Int64>()
        var delta = UndoDelta()
        for edit in edits {
            try MailStore.requireWritableAccount(edit.account, in: db)
            let account = edit.account.rawValue
            let toTrash = edit.add.contains { $0.rawValue == "TRASH" }
            let fromTrash = edit.remove.contains { $0.rawValue == "TRASH" }
            if toTrash && fromTrash { throw StoreError.conflict("label TRASH is both added and removed") }
            let (add, remove) = try resolve(account: account, add: edit.add.filter { $0.rawValue != "TRASH" },
                                            remove: edit.remove.filter { $0.rawValue != "TRASH" }, in: db)
            let targets = try messageTargets(account: account, ids: edit.ids, in: db)
            var after = Dictionary(uniqueKeysWithValues: targets.map { ($0.mid, $0.labels) })
            var moveOp: Int64?
            let moving = targets.filter { toTrash ? !$0.labels.contains("TRASH") : fromTrash && $0.labels.contains("TRASH") }
            if !moving.isEmpty {
                let ids = moving.map { GmailMessageID($0.gmailID) }
                let payload: OperationPayload = toTrash ? .trash(ids: ids) : .untrash(ids: ids)
                let op = try OpWriter.insert(account: account, payload: payload, origin: origin, coalesceKey: nil, in: db)
                try OpWriter.link(op, mids: moving.map(\.mid), in: db)
                ops.append(OperationID(rawValue: op))
                moveOp = op
                for t in moving { LabelOverlay.apply(payload, to: &after[t.mid, default: t.labels]) { _ in nil } }
            }
            let relabel = targets.filter { t in
                let labels = after[t.mid, default: t.labels]
                return add.contains { !labels.contains($0) } || remove.contains { labels.contains($0) }
            }
            if !relabel.isEmpty {
                let op = try OpWriter.modifyLabels(account: account, targets: relabel, add: add, remove: remove,
                                                   origin: origin, dependsOn: moveOp, in: db)
                ops.append(OperationID(rawValue: op))
                for t in relabel {
                    after[t.mid, default: t.labels].formUnion(add)
                    after[t.mid, default: t.labels].subtract(remove)
                }
            }
            for t in targets where after[t.mid, default: t.labels] != t.labels {
                delta.note(edit.account, t, after: after[t.mid, default: t.labels])
                mids.insert(t.mid); tids.insert(t.tid)
            }
        }
        try LabelOverlay.recompute(mids: mids, in: db)
        try ThreadAggregator.refresh(tids: tids, in: db)
        return ActionReceipt(operationIDs: ops, undo: ops.isEmpty ? nil : .modifyMessages(delta.edits))
    }

    static func messageTargets(account: Int64, ids: [GmailMessageID], in db: Database) throws -> [OpTarget] {
        var seen = Set<String>()
        let unique = ids.map(\.rawValue).filter { seen.insert($0).inserted }
        var byID: [String: OpTarget] = [:]
        for start in stride(from: 0, to: unique.count, by: 500) {
            let chunk = Array(unique[start..<min(start + 500, unique.count)])
            for r in try Row.fetchAll(db.cached("""
                SELECT mid, tid, gmail_message_id, label_ids FROM messages
                WHERE account_id = ? AND is_draft = 0 AND gmail_message_id IN (SELECT value FROM json_each(?))
                """), arguments: [account, SQLJSON.stringArray(chunk, encoder: StoreJSON.encoder)]) {
                let id: String = r["gmail_message_id"]
                byID[id] = OpTarget(mid: r["mid"], tid: r["tid"], gmailID: id, labels: Labels.split(r["label_ids"]))
            }
        }
        return unique.compactMap { byID[$0] }
    }

    static func modifyLabels(_ refs: [ThreadRef], add: [GmailLabelID], remove: [GmailLabelID], origin: OperationOrigin,
                             in db: Database) throws -> ActionReceipt {
        var ops: [OperationID] = []
        var mids = Set<Int64>(), tids = Set<Int64>()
        var delta = UndoDelta()
        for (account, accountTids) in try MailStore.byAccount(refs, in: db) {
            try MailStore.requireWritableAccount(account, in: db)
            let (addKeys, removeKeys) = try resolve(account: account.rawValue, add: add, remove: remove, in: db)
            guard !addKeys.isEmpty || !removeKeys.isEmpty else { continue }
            let targets = try Targets.select(account: account.rawValue, tids: accountTids, scope: .visibleElseNonDraft, in: db)
            guard Targets.wouldChange(targets, add: addKeys, remove: removeKeys) else { continue }
            let op = try OpWriter.modifyLabels(account: account.rawValue, targets: targets, add: addKeys, remove: removeKeys,
                                               origin: origin, in: db)
            ops.append(OperationID(rawValue: op))
            delta.note(account, targets, add: addKeys, remove: removeKeys)
            for t in targets { mids.insert(t.mid); tids.insert(t.tid) }
        }
        try LabelOverlay.recompute(mids: mids, in: db)
        try ThreadAggregator.refresh(tids: tids, in: db)
        let undo: MailAction = .modifyLabels(refs, add: remove, remove: add)
        return ActionReceipt(operationIDs: ops, undo: ops.isEmpty ? nil : undo,
                             exactUndo: ops.isEmpty ? nil : delta.exactUndo(of: undo))
    }

    static func modifyMessageLabels(_ account: AccountID, _ ids: [GmailMessageID], add: [GmailLabelID],
                                    remove: [GmailLabelID], origin: OperationOrigin, in db: Database) throws -> ActionReceipt {
        try MailStore.requireWritableAccount(account, in: db)
        let (addKeys, removeKeys) = try resolve(account: account.rawValue, add: add, remove: remove, in: db)
        var seen = Set<String>()
        let unique = ids.map(\.rawValue).filter { seen.insert($0).inserted }
        guard !unique.isEmpty, !addKeys.isEmpty || !removeKeys.isEmpty else { return ActionReceipt(operationIDs: []) }
        var byID: [String: OpTarget] = [:]
        byID.reserveCapacity(unique.count)
        let encoder = StoreJSON.encoder
        for start in stride(from: 0, to: unique.count, by: 500) {
            let chunk = Array(unique[start..<min(start + 500, unique.count)])
            for r in try Row.fetchAll(db.cached("""
                SELECT mid, tid, gmail_message_id, label_ids FROM messages
                WHERE account_id = ? AND gmail_message_id IN (SELECT value FROM json_each(?))
                """), arguments: [account.rawValue, SQLJSON.stringArray(chunk, encoder: encoder)]) {
                let id: String = r["gmail_message_id"]
                byID[id] = OpTarget(mid: r["mid"], tid: r["tid"], gmailID: id, labels: Labels.split(r["label_ids"]))
            }
        }
        let targets = unique.compactMap { byID[$0] }
        let known = Set(targets.map(\.gmailID))
        let op = try OpWriter.modifyLabels(account: account.rawValue, targets: targets,
                                           extraIDs: unique.filter { !known.contains($0) }, add: addKeys,
                                           remove: removeKeys, origin: origin, coalesce: origin != .scheduler, in: db)
        try LabelOverlay.recompute(mids: Set(targets.map(\.mid)), in: db)
        try ThreadAggregator.refresh(tids: Set(targets.map(\.tid)), in: db)
        return ActionReceipt(operationIDs: [OperationID(rawValue: op)],
                             undo: .modifyMessageLabels(account, ids, add: remove, remove: add))
    }

    static func resolve(account: Int64, add: [GmailLabelID], remove: [GmailLabelID],
                        in db: Database) throws -> (add: [String], remove: [String]) {
        let index = try LabelIndex.load(account: account, in: db)
        let entries = (add + remove).map(\.rawValue)
        try ReservedLabels.check(entries, index: index)
        for entry in entries where entry.hasPrefix("oh:") {
            throw StoreError.conflict("\(entry) is a local view, not a Gmail label")
        }
        var addKeys: [String] = []
        for entry in add.map(\.rawValue) {
            guard let key = index.resolve(entry) else { throw StoreError.notFound("label \(entry)") }
            if !addKeys.contains(key) { addKeys.append(key) }
        }
        var removeKeys: [String] = []
        for entry in remove.map(\.rawValue) {
            if let key = index.resolve(entry), !removeKeys.contains(key) { removeKeys.append(key) }
        }
        if let fixed = (addKeys + removeKeys).first(where: { $0 == "DRAFT" || $0 == "SENT" }) {
            throw StoreError.conflict("\(fixed) cannot be added or removed")
        }
        if let both = addKeys.first(where: removeKeys.contains) {
            throw StoreError.conflict("label \(both) is both added and removed")
        }
        return (addKeys, removeKeys)
    }
}

// An op covers messages already in the new state, so a symmetric inverse would change those too (undo of mark read would mark all unread)
struct UndoDelta {
    private struct Change: Hashable {
        var account: AccountID
        var gained: [String]
        var lost: [String]
    }

    private var changes: [Change] = []
    private var ids: [Change: [GmailMessageID]] = [:]
    private var threads = Set<Int64>()
    private var whole = true

    mutating func note(_ account: AccountID, _ targets: [OpTarget], add: [String], remove: [String]) {
        for t in targets {
            let change = Change(account: account, gained: add.filter { !t.labels.contains($0) },
                                lost: remove.filter { t.labels.contains($0) })
            if change.gained.count != add.count || change.lost.count != remove.count { whole = false }
            record(change, t)
        }
    }

    mutating func note(_ account: AccountID, _ target: OpTarget, after: Set<String>) {
        record(Change(account: account, gained: after.subtracting(target.labels).sorted(),
                      lost: target.labels.subtracting(after).sorted()), target)
    }

    private mutating func record(_ change: Change, _ target: OpTarget) {
        guard !change.gained.isEmpty || !change.lost.isEmpty else { return }
        if ids[change] == nil { changes.append(change) }
        ids[change, default: []].append(GmailMessageID(target.gmailID))
        threads.insert(target.tid)
    }

    var edits: [MessageLabelEdit] {
        changes.map { change in
            MessageLabelEdit(account: change.account, ids: ids[change] ?? [], add: change.lost.map { GmailLabelID($0) },
                             remove: change.gained.map { GmailLabelID($0) })
        }
    }

    func exactUndo(of undo: MailAction) -> MailAction? {
        if whole, Self.picksTheSameMessages(undo) { return nil }
        if changes.count == 1, let change = changes.first, let ids = ids[change] {
            return .modifyMessageLabels(change.account, ids, add: change.lost.map { GmailLabelID($0) },
                                        remove: change.gained.map { GmailLabelID($0) })
        }
        if Self.widensToMoreMessages(undo) { return .modifyMessages(edits) }
        let changed = undo.restricted(to: threads)
        return changed == undo ? nil : changed
    }

    // The spam inverses pick other messages than the action did, so a thread-wide one would move messages it never touched
    private static func widensToMoreMessages(_ undo: MailAction) -> Bool {
        switch undo {
        case .markSpam, .markNotSpam: return true
        default: return false
        }
    }

    private static func picksTheSameMessages(_ undo: MailAction) -> Bool {
        switch undo {
        case .archive, .moveToInbox, .markRead, .markUnread, .modifyLabels: return true
        default: return false
        }
    }
}

extension MailAction {
    func restricted(to tids: Set<Int64>) -> MailAction {
        func keep(_ refs: [ThreadRef]) -> [ThreadRef] { refs.filter { tids.contains($0.rowID.rawValue) } }
        switch self {
        case let .archive(refs): return .archive(keep(refs))
        case let .moveToInbox(refs): return .moveToInbox(keep(refs))
        case let .trash(refs): return .trash(keep(refs))
        case let .untrash(refs): return .untrash(keep(refs))
        case let .markRead(refs): return .markRead(keep(refs))
        case let .markUnread(refs): return .markUnread(keep(refs))
        case let .star(refs): return .star(keep(refs))
        case let .unstar(refs): return .unstar(keep(refs))
        case let .markSpam(refs): return .markSpam(keep(refs))
        case let .markNotSpam(refs): return .markNotSpam(keep(refs))
        case let .modifyLabels(refs, add, remove): return .modifyLabels(keep(refs), add: add, remove: remove)
        default: return self
        }
    }
}
