import Foundation
import OpenHumanCloudSync
import OpenHumanCore
import OpenHumanStore

/// The default splits (`DefaultSplits`) an account no longer has, as one record per account,
/// `removed-default-splits/<address>`. Like a list setting it is a set of entries: one field per kind, `e.<kind>`, each
/// with its own clock, so removals made on two devices both stay. It travels as a `Setting` record.
///
/// A default split deleted before sync existed, or while it held only its seed, has no record of its own in the cloud;
/// this record is how the removal reaches other devices. When it arrives, this device's copy of that default split is
/// deleted only while it still holds exactly its seed values; a copy the user changed here stays. A split that took
/// "Name (2)" only because of the deleted copy gets its own name back.
public struct RemovedDefaultSplitsAdapter: CloudAdapter {
    static let prefix = "removed-default-splits/"
    static let entryPrefix = "e."

    private let store: MailStore

    public init(store: MailStore) {
        self.store = store
    }

    public var recordTypes: [CloudRecordType] { [SettingsAdapter.type] }

    public func owns(_ id: CloudRecordID) -> Bool { id.name.hasPrefix(Self.prefix) }

    public func typeName(for id: CloudRecordID) -> String { SettingsAdapter.type.name }

    public func accountEmail(of id: CloudRecordID, values: [String: CloudValue]) -> String? {
        let email = String(id.name.dropFirst(Self.prefix.count)).lowercased()
        return email.isEmpty ? nil : email
    }

    public func deletesByField(_ id: CloudRecordID) -> Bool { true }

    public func absenceMeansDeletion(_ id: CloudRecordID, last: [String: CloudValue]) async -> Bool {
        guard let email = accountEmail(of: id, values: last), let accounts = try? AccountLookup(store: store) else { return false }
        return accounts.idByEmail[email] != nil
    }

    static func recordID(email: String) -> CloudRecordID {
        CloudRecordID(zone: .account(email: email), name: prefix + email.lowercased())
    }

    public func snapshot() async throws -> [CloudRecordID: [String: CloudValue]] {
        let accounts = try AccountLookup(store: store)
        var out: [CloudRecordID: [String: CloudValue]] = [:]
        for email in accounts.emails {
            let values = try removed(email: email)
            if !values.isEmpty { out[Self.recordID(email: email)] = values }
        }
        return out
    }

    public func snapshot(of id: CloudRecordID) async throws -> [String: CloudValue]? {
        guard let email = accountEmail(of: id, values: [:]), id == Self.recordID(email: email),
              try AccountLookup(store: store).idByEmail[email] != nil else { return nil }
        let values = try removed(email: email)
        return values.isEmpty ? nil : values
    }

    private func removed(email: String) throws -> [String: CloudValue] {
        var out: [String: CloudValue] = [:]
        for kind in DefaultSplits.Kind.allCases {
            guard try store.isRemovedDefaultSplit(syncID: DefaultSplits.syncID(accountEmail: email, kind: kind)) else { continue }
            out[Self.entryPrefix + kind.rawValue] = .string(kind.rawValue)
        }
        return out
    }

    public func apply(_ id: CloudRecordID, values: [String: CloudValue]?, context: AdapterContext) async throws -> ApplyResult {
        guard let email = accountEmail(of: id, values: [:]), id == Self.recordID(email: email) else {
            throw CloudAdapterError.malformedRecord(id.name)
        }
        guard let account = try AccountLookup(store: store).idByEmail[email] else { return ApplyResult(.deferred) }
        // An entry cleared elsewhere brings nothing back here
        guard let values else { return ApplyResult(.applied) }
        var deleted = false
        for kind in DefaultSplits.Kind.allCases {
            guard let entry = values[Self.entryPrefix + kind.rawValue], entry != .null else { continue }
            let syncID = DefaultSplits.syncID(accountEmail: email, kind: kind)
            guard let local = try store.splitID(syncID: syncID) else {
                try store.markRemovedDefaultSplit(syncID: syncID)
                continue
            }
            guard let split = try store.splits(account: account).first(where: { $0.id == local }),
                  Self.holdsSeed(split, DefaultSplits.seed(kind)) else { continue }
            try store.deleteSplit(local)
            deleted = true
        }
        guard deleted else { return ApplyResult(.applied) }
        try await SplitsAdapter.releaseCollisionNames(store: store, account: account, email: email, context: context)
        return ApplyResult(.applied, placementAccounts: [account])
    }

    static func holdsSeed(_ split: SplitItem, _ seed: DefaultSplits.Seed) -> Bool {
        split.name == seed.name && split.ruleText == seed.ruleText && split.position == seed.position && split.enabled
            && split.isImportanceSplit == seed.isImportanceSplit
    }
}
