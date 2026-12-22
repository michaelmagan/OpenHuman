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
            guard let edit = Self.retryEdit(op) else {
                throw StoreError.conflict("a failed \(op.kind.rawValue) operation cannot be retried")
            }
            let receipt = try Self.apply(.modifyMessages([edit]), origin: origin, in: db)
            try db.execute(sql: "DELETE FROM pending_operations WHERE op_id = ? AND status = 'failed'",
                           arguments: [id.rawValue])
            return receipt
        }
    }

    /// The message-level change that redoes a failed op; nil for kinds Retry does not run again.
    static func retryEdit(_ op: OperationItem) -> MessageLabelEdit? {
        switch op.payload {
        case let .modifyLabels(ids, add, remove, addNames):
            // Why: a label that was to be created by name has no id to apply yet
            guard addNames.isEmpty else { return nil }
            return MessageLabelEdit(account: op.accountID, ids: ids, add: add, remove: remove)
        case let .trash(ids):
            return MessageLabelEdit(account: op.accountID, ids: ids, add: [GmailLabelID("TRASH")], remove: [])
        // Why: an untrash brings messages back to the Inbox, as the action that queued it does
        case let .untrash(ids):
            return MessageLabelEdit(account: op.accountID, ids: ids, add: [GmailLabelID("INBOX")],
                                    remove: [GmailLabelID("TRASH")])
        case .upsertDraft, .deleteDraft, .sendDraft, .createLabel:
            return nil
        }
    }
}
