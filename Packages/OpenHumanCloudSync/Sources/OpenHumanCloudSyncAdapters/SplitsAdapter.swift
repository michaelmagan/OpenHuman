import Foundation
import OpenHumanCloudSync
import OpenHumanCore
import OpenHumanStore

/// Splits, matched across devices by sync id and by account address.
///
/// The splits a new account starts with (Important, Calendar) have a sync id derived from the account address and
/// their kind (`DefaultSplits`), so every device seeds the same records and they never appear twice. Their seed values
/// are known on every device: a field still at its seed never wins over a value the user set on another device, and a
/// seeded importance flag never takes or moves the importance role. A default split this account no longer has here
/// (`MailStore.isRemovedDefaultSplit`) is never created from another device's copy.
/// Splits are never merged by name or rule; two splits that meet under one name keep both.
public struct SplitsAdapter: CloudAdapter {
    public static let type = CloudRecordType("Split", policy: .perField)
    static let prefix = "split."

    private let store: MailStore

    public init(store: MailStore) {
        self.store = store
    }

    public var recordTypes: [CloudRecordType] { [Self.type] }

    public func owns(_ id: CloudRecordID) -> Bool { id.name.hasPrefix(Self.prefix) }

    public func typeName(for id: CloudRecordID) -> String { Self.type.name }

    public func modifiedAt(_ id: CloudRecordID) async -> Date? {
        guard let syncID = RecordNames.syncID(id, prefix: Self.prefix) else { return nil }
        return try? store.updatedAt(splitSyncID: syncID)
    }

    public func snapshot() async throws -> [CloudRecordID: [String: CloudValue]] {
        let accounts = try AccountLookup(store: store)
        var out: [CloudRecordID: [String: CloudValue]] = [:]
        for (account, email) in accounts.emailByID {
            out.merge(try records(account: account, email: email)) { first, _ in first }
        }
        return out
    }

    public func snapshot(of id: CloudRecordID) async throws -> [String: CloudValue]? {
        let accounts = try AccountLookup(store: store)
        guard let email = accounts.emails.first(where: { CloudZoneID.account(email: $0) == id.zone }),
              let account = accounts.idByEmail[email] else { return nil }
        return try records(account: account, email: email)[id]
    }

    private func records(account: AccountID, email: String) throws -> [CloudRecordID: [String: CloudValue]] {
        let syncIDs = try store.splitSyncIDs(account: account)
        var out: [CloudRecordID: [String: CloudValue]] = [:]
        for split in try store.splits(account: account) {
            guard let syncID = syncIDs[split.id] else { continue }
            let id = CloudRecordID(zone: .account(email: email), name: RecordNames.make(Self.prefix, syncID))
            out[id] = Self.values(email: email, name: split.name, position: split.position, rule: split.ruleText,
                                  enabled: split.enabled, importance: split.isImportanceSplit)
        }
        return out
    }

    private static func values(email: String, name: String, position: Int, rule: String, enabled: Bool,
                               importance: Bool) -> [String: CloudValue] {
        ["account": .string(email), "name": .string(name), "position": .int(Int64(position)), "rule": .string(rule),
         "enabled": .bool(enabled), "importance": .bool(importance)]
    }

    public func seedValues(for id: CloudRecordID) async -> [String: CloudValue]? {
        guard let syncID = RecordNames.syncID(id, prefix: Self.prefix), let accounts = try? AccountLookup(store: store),
              let email = accounts.emails.first(where: { CloudZoneID.account(email: $0) == id.zone }),
              let kind = DefaultSplits.kind(ofSyncID: syncID, accountEmail: email) else { return nil }
        let seed = DefaultSplits.seed(kind)
        return Self.values(email: email, name: seed.name, position: seed.position, rule: seed.ruleText, enabled: true,
                           importance: seed.isImportanceSplit)
    }

    public func absenceMeansDeletion(_ id: CloudRecordID, last: [String: CloudValue]) async -> Bool {
        guard let email = last.string("account"), let accounts = try? AccountLookup(store: store) else { return false }
        // Why: a split whose id the store renamed still exists here under its new id; other devices may hold the old one
        if let syncID = RecordNames.syncID(id, prefix: Self.prefix) {
            guard let renamed = try? store.isRenamedSyncID(syncID), !renamed else { return false }
        }
        return accounts.idByEmail[email.lowercased()] != nil
    }

    public func apply(_ id: CloudRecordID, values: [String: CloudValue]?, context: AdapterContext) async throws -> ApplyResult {
        guard let syncID = RecordNames.syncID(id, prefix: Self.prefix) else { throw CloudAdapterError.malformedRecord(id.name) }
        guard let values else { return try await delete(id, syncID, context: context) }
        guard let email = values.string("account"), let name = values.string("name"), let rule = values.string("rule") else {
            throw CloudAdapterError.malformedRecord(id.name)
        }
        let accounts = try AccountLookup(store: store)
        guard let account = accounts.idByEmail[email.lowercased()] else { return ApplyResult(.deferred) }
        let enabled = values.bool("enabled") ?? true
        let position = values.int("position")
        let wantsImportance = values.bool("importance") ?? false
        // Why: the role belongs to one split per account; a value no person set must never move it
        let roleIsSeed = context.seedFields.contains("importance")

        let existing = try store.splits(account: account)
        if let localID = try store.splitID(syncID: syncID), let current = existing.first(where: { $0.id == localID }) {
            let title = uniqueName(name, among: existing, except: localID)
            if current.name != title || current.ruleText != rule || current.enabled != enabled
                || (position != nil && current.position != position) {
                _ = try store.upsertSplit(account: account, id: localID, name: title, ruleText: rule, position: position,
                                          enabled: enabled)
            }
            if !roleIsSeed {
                try syncImportanceRole(account: account, split: localID, wants: wantsImportance, current: current.isImportanceSplit)
            }
            return ApplyResult(.applied, placementAccounts: [account])
        }
        // Why: the user deleted this default split here (or changed it beyond recognition) before sync existed; the
        // copy another device seeded must not bring it back
        if DefaultSplits.kind(ofSyncID: syncID, accountEmail: email) != nil, try store.isRemovedDefaultSplit(syncID: syncID) {
            return ApplyResult(.ignored)
        }
        let created = try store.upsertSplit(account: account, id: SplitID(syncID), name: uniqueName(name, among: existing, except: nil),
                                            ruleText: rule, position: position, enabled: enabled)
        if !roleIsSeed {
            try syncImportanceRole(account: account, split: created, wants: wantsImportance, current: false)
        }
        return ApplyResult(.applied, placementAccounts: [account])
    }

    private func delete(_ id: CloudRecordID, _ syncID: String, context: AdapterContext) async throws -> ApplyResult {
        // An id this device does not hold (never had, or already gone) changes nothing here
        guard let local = try store.splitID(syncID: syncID) else { return ApplyResult(.applied) }
        try store.deleteSplit(local)
        let accounts = try AccountLookup(store: store)
        if let email = accounts.emails.first(where: { CloudZoneID.account(email: $0) == id.zone }),
           let account = accounts.idByEmail[email] {
            try await Self.releaseCollisionNames(store: store, account: account, email: email, context: context)
        }
        return ApplyResult(.applied, placementAccounts: [nil])
    }

    // Why: a split named "Name (2)" here only because another split held "Name" gets its own name back once that split
    // is gone. Its record already holds that name, so nothing is sent for it.
    static func releaseCollisionNames(store: MailStore, account: AccountID, email: String, context: AdapterContext) async throws {
        let splits = try store.splits(account: account)
        let syncIDs = try store.splitSyncIDs(account: account)
        var taken = Set(splits.map(\.name))
        for split in splits {
            guard let syncID = syncIDs[split.id] else { continue }
            let id = CloudRecordID(zone: .account(email: email), name: RecordNames.make(prefix, syncID))
            guard let wanted = await context.engineValues(id)?.string("name"), wanted != split.name, !taken.contains(wanted),
                  isCollisionName(split.name, of: wanted) else { continue }
            _ = try store.upsertSplit(account: account, id: split.id, name: wanted, ruleText: split.ruleText,
                                      position: split.position, enabled: split.enabled)
            taken.remove(split.name)
            taken.insert(wanted)
        }
    }

    /// True for a name `uniqueName` makes from `base`: "base (n)" with n of 2 or more
    static func isCollisionName(_ name: String, of base: String) -> Bool {
        guard name.hasPrefix(base + " ("), name.hasSuffix(")") else { return false }
        return Int(name.dropFirst(base.count + 2).dropLast()).map { $0 >= 2 } ?? false
    }

    private func syncImportanceRole(account: AccountID, split: SplitID, wants: Bool, current: Bool) throws {
        if wants, !current {
            try store.setImportanceSplit(account: account, split)
        } else if !wants, current {
            try store.setImportanceSplit(account: account, nil)
        }
    }

    // Split names are unique within an account. Two different splits that meet under one name keep both.
    private func uniqueName(_ name: String, among splits: [SplitItem], except: SplitID?) -> String {
        let taken = Set(splits.filter { $0.id != except }.map(\.name))
        guard taken.contains(name) else { return name }
        var n = 2
        while taken.contains("\(name) (\(n))") { n += 1 }
        return "\(name) (\(n))"
    }
}
