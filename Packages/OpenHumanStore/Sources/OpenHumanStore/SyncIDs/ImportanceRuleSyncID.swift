import Foundation
import GRDB
import OpenHumanCore

/// The id an importance rule gets when it is created: a UUIDv5 over its normalised content, so the same rule made on
/// two devices converges on one record. An edit keeps the id the rule already has.
public enum ImportanceRuleSyncID {
    private static let namespace = UUID(uuidString: "b7e2c9d4-3a5f-4c18-9e60-2d8a41f7c3b5")!

    /// `accountEmail` is nil for a rule that applies to every account. `splitSyncID` is the sync id of the split an
    /// exemption names. Kind, value, effect and source are the raw values the store keeps; the value is already
    /// normalised by the store.
    public static func make(accountEmail: String?, kind: String, value: String, effect: String, splitSyncID: String?,
                            source: String) -> String {
        let fields = ["importance-rule", accountEmail?.lowercased() ?? "*", kind, value, effect, splitSyncID ?? "", source]
        return ReminderIdentity.uuidV5(namespace: namespace, name: fields.joined(separator: "\u{1F}"))
    }

    // Why: the split is named by its sync id, the name every device shares; its local id differs per device for the
    // splits an account starts with
    static func make(_ d: ImportanceRuleDefinition, in db: Database) throws -> String {
        let email = try d.accountID.flatMap {
            try String.fetchOne(db, sql: "SELECT email FROM accounts WHERE account_id = ?", arguments: [$0.rawValue])
        }
        let splitSyncID = try d.splitID.map { split in
            try String.fetchOne(db, sql: "SELECT sync_id FROM splits WHERE split_id = ?", arguments: [split.rawValue])
                ?? split.rawValue
        }
        return make(accountEmail: email, kind: d.kind.rawValue, value: d.value, effect: d.effect.rawValue,
                    splitSyncID: splitSyncID, source: d.source.rawValue)
    }

    /// The content id, unless another rule holds it already (an older rule was edited into this content and kept its
    /// own id); then a random one, because the column is unique.
    static func unused(for d: ImportanceRuleDefinition, in db: Database) throws -> String {
        let id = try make(d, in: db)
        let taken = try Int.fetchOne(db, sql: "SELECT 1 FROM importance_rules WHERE sync_id = ?", arguments: [id]) != nil
        return taken ? UUID().uuidString : id
    }
}
