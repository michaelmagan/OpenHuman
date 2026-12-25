// Retry on a failed label, trash or untrash op runs it again on the messages it held when it failed, not on the
// conversations those messages belong to. A reply that arrived since the failure is not part of that change.
import Foundation
import GRDB
import OpenHumanCore

extension MailStore {
    /// Queues a failed op's change again for exactly the messages it still held, and clears the failure in the same
    /// write. The change is a new op, so it runs after everything queued since the failure, and it can be undone like
    /// any other action. Messages already in the requested state are left alone.
    public func retryFailedOperation(_ id: OperationID, origin: OperationOrigin) throws -> ActionReceipt {
        try write { db in
            guard let op = try Self.operationItem(id: id.rawValue, in: db), op.status == .failed else {
                throw StoreError.notFound("failed operation \(id.rawValue)")
            }
            let followers = op.kind == .untrash ? try Self.failedFollowers(of: op.id, in: db) : []
            guard let edits = Self.retryEdits(op, followers: followers) else {
                throw StoreError.conflict("a failed \(op.kind.rawValue) operation cannot be retried")
            }
            let receipt = try Self.apply(.modifyMessages(edits), origin: origin, in: db)
            for row in [op] + followers {
                try db.execute(sql: "DELETE FROM pending_operations WHERE op_id = ? AND status = 'failed'",
                               arguments: [row.id.rawValue])
            }
            return receipt
        }
    }

    /// The label ops that were to follow a failed op and failed with it. An untrash is followed by the labels it
    /// restores: INBOX for the Untrash action, the exact earlier labels for an Undo of a trash.
    static func failedFollowers(of id: OperationID, in db: Database) throws -> [OperationItem] {
        try Int64.fetchAll(db, sql: """
            SELECT op_id FROM pending_operations
            WHERE depends_on = ? AND status = 'failed' AND kind = 'modify_labels' AND last_error_code = 'dependency_failed'
            ORDER BY op_id
            """, arguments: [id.rawValue]).compactMap { try operationItem(id: $0, in: db) }
            .filter { if case let .modifyLabels(_, _, _, addNames) = $0.payload { addNames.isEmpty } else { false } }
    }

    /// The message-level changes that redo a failed op; nil for kinds Retry does not run again. An untrash takes the
    /// labels of the ops that failed because it did, so it restores what the change meant to restore, and no more.
    static func retryEdits(_ op: OperationItem, followers: [OperationItem] = []) -> [MessageLabelEdit]? {
        let trash = GmailLabelID("TRASH")
        switch op.payload {
        case let .modifyLabels(ids, add, remove, addNames):
            // Why: a label that was to be created by name has no id to apply yet
            guard addNames.isEmpty else { return nil }
            return [MessageLabelEdit(account: op.accountID, ids: ids, add: add, remove: remove)]
        case let .trash(ids):
            return [MessageLabelEdit(account: op.accountID, ids: ids, add: [trash], remove: [])]
        case let .untrash(ids):
            let moving = Set(ids)
            var left = moving
            var edits: [MessageLabelEdit] = []
            for follower in followers {
                guard case let .modifyLabels(theirs, add, remove, _) = follower.payload else { continue }
                // Why: an exact undo can relabel messages that were not in Trash in the same follower op
                let out = theirs.filter { !moving.contains($0) }
                let back = theirs.filter { left.contains($0) }
                if !back.isEmpty {
                    edits.append(MessageLabelEdit(account: op.accountID, ids: back, add: add, remove: remove + [trash]))
                }
                if !out.isEmpty { edits.append(MessageLabelEdit(account: op.accountID, ids: out, add: add, remove: remove)) }
                left.subtract(back)
            }
            let rest = ids.filter(left.contains)
            if !rest.isEmpty { edits.append(MessageLabelEdit(account: op.accountID, ids: rest, add: [], remove: [trash])) }
            return edits
        case .upsertDraft, .deleteDraft, .sendDraft, .createLabel, .renameLabel, .deleteLabel:
            return nil
        }
    }
}
