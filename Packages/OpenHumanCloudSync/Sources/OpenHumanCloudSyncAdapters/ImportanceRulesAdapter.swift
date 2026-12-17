import Foundation
import OpenHumanCloudSync
import OpenHumanCore
import OpenHumanStore

/// Importance rules: important and never-important senders, domains, keywords and labels, and the exemptions that
/// keep a conversation in a split. The id of a rule comes from its content (an exemption names its split by the
/// split's sync id), so the same rule made on two devices before they met is one record. VIP and block lists that live
/// in settings travel with `SettingsAdapter`. Rules the on-device classifier made (`source == ai`) stay on the device
/// that made them.
public struct ImportanceRulesAdapter: CloudAdapter {
    public static let type = CloudRecordType("ImportanceRule", policy: .perField)
    static let prefix = "rule."

    private let store: MailStore

    public init(store: MailStore) {
        self.store = store
    }

    public var recordTypes: [CloudRecordType] { [Self.type] }

    public func owns(_ id: CloudRecordID) -> Bool { id.name.hasPrefix(Self.prefix) }

    public func typeName(for id: CloudRecordID) -> String { Self.type.name }

    public func modifiedAt(_ id: CloudRecordID) async -> Date? {
        guard let syncID = RecordNames.syncID(id, prefix: Self.prefix) else { return nil }
        return try? store.updatedAt(importanceRuleSyncID: syncID)
    }

    public func snapshot() async throws -> [CloudRecordID: [String: CloudValue]] {
        let accounts = try AccountLookup(store: store)
        let syncIDs = try store.importanceRuleSyncIDs(account: nil)
        var splitSyncIDs: [SplitID: String] = [:]
        for account in accounts.emailByID.keys {
            splitSyncIDs.merge(try store.splitSyncIDs(account: account)) { first, _ in first }
        }
        var out: [CloudRecordID: [String: CloudValue]] = [:]
        for rule in try store.importanceRules(account: nil) {
            let definition = rule.definition
            guard definition.source == .user, let syncID = syncIDs[rule.id],
                  let zone = accounts.zone(for: definition.accountID) else { continue }
            var values: [String: CloudValue] = ["kind": .string(definition.kind.rawValue), "value": .string(definition.value),
                                                "effect": .string(definition.effect.rawValue), "source": .string("user")]
            if let account = definition.accountID, let email = accounts.emailByID[account] { values["account"] = .string(email) }
            if let split = definition.splitID {
                guard let splitSync = splitSyncIDs[split] else { continue }
                values["split"] = .string(splitSync)
            }
            out[CloudRecordID(zone: zone, name: RecordNames.make(Self.prefix, syncID))] = values
        }
        return out
    }

    public func absenceMeansDeletion(_ id: CloudRecordID, last: [String: CloudValue]) async -> Bool {
        // Why: a rule whose id the store renamed still exists here under its new id; other devices may hold the old one
        if let syncID = RecordNames.syncID(id, prefix: Self.prefix) {
            guard let renamed = try? store.isRenamedSyncID(syncID), !renamed else { return false }
        }
        if let email = last.string("account") {
            guard let accounts = try? AccountLookup(store: store), accounts.idByEmail[email.lowercased()] != nil else {
                return false
            }
        }
        // Why: deleting a split deletes its exemptions with it on this device; that is not the user deleting the rule,
        // and a delete sent for it would remove the exemption from devices where the split still exists
        if let split = last.string("split") {
            guard (try? store.splitID(syncID: split)) != nil else { return false }
        }
        return true
    }

    public func apply(_ id: CloudRecordID, values: [String: CloudValue]?, context: AdapterContext) async throws -> ApplyResult {
        guard let syncID = RecordNames.syncID(id, prefix: Self.prefix) else { throw CloudAdapterError.malformedRecord(id.name) }
        guard let values else {
            guard let local = try store.importanceRuleID(syncID: syncID) else { return ApplyResult(.applied) }
            _ = try store.deleteImportanceRules([local])
            return ApplyResult(.applied, placementAccounts: [nil])
        }
        guard let kindText = values.string("kind"), let kind = ImportanceMatchKind(rawValue: kindText),
              let value = values.string("value"), let effectText = values.string("effect"),
              let effect = ImportanceEffect(rawValue: effectText) else {
            throw CloudAdapterError.malformedRecord(id.name)
        }
        guard (values.string("source") ?? "user") == ImportanceRuleSource.user.rawValue else { return ApplyResult(.ignored) }
        let accounts = try AccountLookup(store: store)
        var account: AccountID?
        if let email = values.string("account") {
            guard let local = accounts.idByEmail[email.lowercased()] else { return ApplyResult(.deferred) }
            account = local
        }
        var split: SplitID?
        if let splitSync = values.string("split") {
            guard let local = try store.splitID(syncID: splitSync) else { return ApplyResult(.deferred) }
            split = local
        }
        let definition = ImportanceRuleDefinition(accountID: account, kind: kind, value: value, effect: effect, splitID: split,
                                                  source: .user)
        if let local = try store.importanceRuleID(syncID: syncID) {
            return try update(local, to: definition, record: id, account: account, alias: nil)
        }
        // Why: this record stands for an equal rule kept here under another id. An edit to it is an edit to that rule;
        // adding it would leave the old rule next to the new one
        if let alias = context.alias, let aliasSync = RecordNames.syncID(alias, prefix: Self.prefix),
           let local = try store.importanceRuleID(syncID: aliasSync) {
            return try update(local, to: definition, record: id, account: account, alias: alias)
        }
        let receipt = try store.addImportanceRule(definition, syncID: syncID)
        guard let rule = receipt.ruleIDs.first,
              let held = try store.importanceRuleSyncIDs(account: account)[rule], held != syncID else {
            return ApplyResult(.applied, placementAccounts: [account])
        }
        // An equal rule was here already under another id. One nobody else knows takes the remote id; one that is
        // synced already keeps its id and this record stands for it, so a delete of either reaches the other.
        let twin = CloudRecordID(zone: id.zone, name: RecordNames.make(Self.prefix, held))
        if await context.isKnown(twin) {
            return ApplyResult(.applied, placementAccounts: [account], alias: twin)
        }
        try store.setImportanceRuleSyncID(rule, to: syncID)
        return ApplyResult(.applied, placementAccounts: [account])
    }

    // Why: the store keeps one rule per content and an update removes an equal rule. When the edit makes the record's
    // own rule equal to a rule kept here under another id, that rule stays and the record's rule goes, and the record
    // stands for the one that stayed: no id disappears that other devices would take for a deletion. (A rule reached
    // through `alias` belongs to another record, so it is only updated.)
    private func update(_ local: ImportanceRuleID, to definition: ImportanceRuleDefinition, record id: CloudRecordID,
                        account: AccountID?, alias: CloudRecordID?) throws -> ApplyResult {
        if alias == nil,
           let twin = try store.importanceRules(account: nil).first(where: { $0.id != local && $0.definition == definition }),
           let twinSync = try store.importanceRuleSyncIDs(account: nil)[twin.id] {
            _ = try store.deleteImportanceRules([local])
            return ApplyResult(.applied, placementAccounts: [account],
                               alias: CloudRecordID(zone: id.zone, name: RecordNames.make(Self.prefix, twinSync)))
        }
        _ = try store.updateImportanceRule(local, to: definition)
        return ApplyResult(.applied, placementAccounts: [account], alias: alias)
    }
}
