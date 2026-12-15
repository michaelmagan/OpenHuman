import Foundation
import GRDB
import OpenHumanCore

/// Renaming and deleting a user's own Gmail labels. System labels, categories and the app's `OpenHuman/` labels
/// are never editable.
enum LabelEdits {
    static func isAppLabel(_ name: String) -> Bool {
        name.caseInsensitiveCompare(OHGmailLabels.root) == .orderedSame
            || name.lowercased().hasPrefix(ScheduleLabel.prefix.lowercased())
    }

    private static func editableLabel(account: AccountID, key: String, in db: Database) throws -> Row {
        try MailStore.requireWritableAccount(account, in: db)
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM labels WHERE account_id = ? AND key = ?",
                                         arguments: [account.rawValue, key]) else {
            throw StoreError.notFound("label \(key)")
        }
        guard (row["kind"] as String) == "user" else { throw StoreError.conflict("only your own labels can be edited") }
        let name: String = row["name"]
        guard !isAppLabel(name) else { throw StoreError.reservedLabel(name) }
        return row
    }

    /// The latest queued rename or delete of the label, so edits of one label reach Gmail in order.
    private static func lastLabelOp(account: Int64, key: String, in db: Database) throws -> Int64? {
        try Int64.fetchOne(db, sql: """
            SELECT op_id FROM pending_operations
            WHERE account_id = ? AND kind IN ('rename_label', 'delete_label') AND status IN ('pending', 'in_flight')
              AND instr(payload_json, ?) > 0
            ORDER BY op_id DESC LIMIT 1
            """, arguments: [account, "\"labelID\":\"\(key)\""])
    }

    static func rename(account: AccountID, labelID: GmailLabelID, to newName: String, origin: OperationOrigin,
                       in db: Database) throws -> ActionReceipt {
        let key = labelID.rawValue
        let row = try editableLabel(account: account, key: key, in: db)
        let old: String = row["name"]
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw StoreError.conflict("label name is empty") }
        guard ScheduleLabel.parse(name) == .notOurs, !isAppLabel(name) else { throw StoreError.reservedLabel(name) }
        guard name != old else { return ActionReceipt(operationIDs: []) }
        let clash = try Bool.fetchOne(db, sql: """
            SELECT EXISTS (SELECT 1 FROM labels WHERE account_id = ? AND key != ? AND name = ? COLLATE NOCASE
                           AND kind IN ('system', 'category', 'user'))
            """, arguments: [account.rawValue, key, name]) ?? false
        guard !clash else { throw StoreError.conflict("a label named \(name) exists") }
        try db.execute(sql: """
            UPDATE labels SET name = ?, display_name = ?, is_hidden = ?, updated_at = ? WHERE account_id = ? AND key = ?
            """, arguments: [name, name.split(separator: "/").last.map(String.init) ?? name, LabelVisibility.isHidden(name: name),
                             nowMillis(), account.rawValue, key])
        let after = try lastLabelOp(account: account.rawValue, key: key, in: db)
        let op = try OpWriter.insert(account: account.rawValue, payload: .renameLabel(labelID: labelID, name: name),
                                     origin: origin, coalesceKey: nil, dependsOn: after, in: db)
        return ActionReceipt(operationIDs: [OperationID(rawValue: op)],
                             undo: .renameLabel(account, labelID: labelID, to: old))
    }

    static func delete(account: AccountID, labelID: GmailLabelID, origin: OperationOrigin,
                       in db: Database) throws -> ActionReceipt {
        let key = labelID.rawValue
        _ = try editableLabel(account: account, key: key, in: db)
        let after = try lastLabelOp(account: account.rawValue, key: key, in: db)
        try removeLocally(key: key, account: account.rawValue, in: db)
        let op = try OpWriter.insert(account: account.rawValue, payload: .deleteLabel(labelID: labelID), origin: origin,
                                     coalesceKey: nil, dependsOn: after, in: db)
        return ActionReceipt(operationIDs: [OperationID(rawValue: op)])
    }

    /// Drops the label row and takes it off every conversation. Safe to repeat.
    static func removeLocally(key: String, account: Int64, in db: Database) throws {
        guard let rid = try Int64.fetchOne(db, sql: "SELECT label_rid FROM labels WHERE account_id = ? AND key = ?",
                                           arguments: [account, key]) else { return }
        let tids = try MailStore.threadsCarrying(keys: [key], account: account, in: db)
        try db.execute(sql: "DELETE FROM labels WHERE label_rid = ?", arguments: [rid])
        try ThreadAggregator.refresh(tids: tids, in: db)
    }
}

extension MailStore {
    func removeLabelLocally(key: String, account: AccountID) throws {
        try write { db in try LabelEdits.removeLocally(key: key, account: account.rawValue, in: db) }
    }

    /// Applies Gmail's answer to a rename unless a newer rename of the same label is still queued.
    func applyRenamedLabel(_ label: LabelUpsert, account: AccountID, finishing op: OperationID) throws {
        let newerQueued = try read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM pending_operations
                               WHERE account_id = ? AND kind = 'rename_label' AND status IN ('pending', 'in_flight')
                                 AND op_id != ? AND instr(payload_json, ?) > 0)
                """, arguments: [account.rawValue, op.rawValue, "\"labelID\":\"\(label.gmailLabelID.rawValue)\""]) ?? false
        }
        guard !newerQueued else { return }
        try upsertLabels([label], account: account, removeMissing: false)
    }
}
