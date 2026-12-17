import Foundation
import OpenHumanCloudSync
import OpenHumanCore
import OpenHumanStore

/// What an adapter did with a record that arrived from another device.
public enum ApplyOutcome: Sendable, Equatable {
    /// The local state now matches the record
    case applied
    /// Not applied yet: the account it belongs to or a split it names is not on this device.
    /// It is tried again after every pass, so it lands once the missing piece arrives.
    case deferred
    /// Deliberately not applied and not to be retried
    case ignored
}

public struct ApplyResult: Sendable, Equatable {
    public var outcome: ApplyOutcome
    /// Accounts whose thread placement has to be computed again; `nil` stands for every account
    public var placementAccounts: [AccountID?]
    /// Applied without a part that is not on this device yet (a snippet file); applied again after every pass
    public var retry: Bool
    /// The record stands for an equal local item kept under another id; a delete of either reaches the other
    public var alias: CloudRecordID?

    public init(_ outcome: ApplyOutcome, placementAccounts: [AccountID?] = [], retry: Bool = false,
                alias: CloudRecordID? = nil) {
        self.outcome = outcome
        self.placementAccounts = placementAccounts
        self.retry = retry
        self.alias = alias
    }
}

/// Lets an adapter ask for what only the engine and the ledger know.
public struct AdapterContext: Sendable {
    /// The current merged values of a record held by the engine
    public var engineValues: @Sendable (_ id: CloudRecordID) async -> [String: CloudValue]?
    /// True when the record was synced from or to this device, or the engine holds it: it may be in use elsewhere
    public var isKnown: @Sendable (_ id: CloudRecordID) async -> Bool
    /// The fields of the record being applied that hold only a seed (a value every device makes by itself, not set by
    /// a person). Such a field never moves state that is unique per account, such as the importance role.
    public var seedFields: Set<String>
    /// The local item the record stands for when this device keeps it under another id
    public var alias: CloudRecordID?

    public init(engineValues: @escaping @Sendable (CloudRecordID) async -> [String: CloudValue]? = { _ in nil },
                isKnown: @escaping @Sendable (CloudRecordID) async -> Bool = { _ in false },
                seedFields: Set<String> = [], alias: CloudRecordID? = nil) {
        self.engineValues = engineValues
        self.isKnown = isKnown
        self.seedFields = seedFields
        self.alias = alias
    }
}

public enum CloudAdapterError: Error, Sendable, Equatable {
    case malformedRecord(String)
}

/// One kind of synced local data. It reads the whole local state as records and applies a record to the local store.
/// It never touches the sync queue, the lease or the change feed; it goes through the store's public API only.
public protocol CloudAdapter: Sendable {
    var recordTypes: [CloudRecordType] { get }

    /// True when the record belongs to this adapter
    func owns(_ id: CloudRecordID) -> Bool
    func typeName(for id: CloudRecordID) -> String

    /// Every item this device holds, as record id and current field values. Items of an account that is
    /// not on this device do not appear.
    func snapshot() async throws -> [CloudRecordID: [String: CloudValue]]

    /// The current values of one item, nil when this device does not hold it
    func snapshot(of id: CloudRecordID) async throws -> [String: CloudValue]?

    /// The values every device gives this item on its own (the splits a new account starts with), or nil for an item
    /// only a person makes. A field equal to its seed was not set by the user, so it never wins over a real value.
    func seedValues(for id: CloudRecordID) async -> [String: CloudValue]?

    /// False when a missing local item says nothing about deletion: the item went with something else (its split),
    /// or it can never be deleted.
    func absenceMeansDeletion(_ id: CloudRecordID, last: [String: CloudValue]) async -> Bool

    /// True for an item whose fields are independent entries (a list setting): a removal clears every entry instead of
    /// deleting the record, so an entry another device adds at the same time survives.
    func deletesByField(_ id: CloudRecordID) -> Bool

    /// Applies one record. `values` is nil when the record was deleted. Throws when the local store refuses.
    func apply(_ id: CloudRecordID, values: [String: CloudValue]?, context: AdapterContext) async throws -> ApplyResult

    /// Adds what the cheap snapshot leaves out (file bytes) before a record is uploaded. `existing` is what the engine
    /// holds for the record now.
    func prepareUpload(_ id: CloudRecordID, values: [String: CloudValue],
                       existing: [String: CloudValue]?) async throws -> [String: CloudValue]

    /// The Google address of the account a record belongs to, nil for a record of every account
    func accountEmail(of id: CloudRecordID, values: [String: CloudValue]) -> String?

    /// When the item was last changed on this device, nil when the store does not know. A record sent for the first
    /// time (again after a reset) is dated by it, so it never beats a newer value from another device.
    func modifiedAt(_ id: CloudRecordID) async -> Date?
}

extension CloudAdapter {
    public func snapshot(of id: CloudRecordID) async throws -> [String: CloudValue]? { try await snapshot()[id] }
    public func seedValues(for id: CloudRecordID) async -> [String: CloudValue]? { nil }
    public func deletesByField(_ id: CloudRecordID) -> Bool { false }
    public func prepareUpload(_ id: CloudRecordID, values: [String: CloudValue],
                              existing: [String: CloudValue]?) async throws -> [String: CloudValue] { values }
    public func accountEmail(of id: CloudRecordID, values: [String: CloudValue]) -> String? {
        if case .string(let email)? = values["account"] { return email.lowercased() }
        return nil
    }
    public func modifiedAt(_ id: CloudRecordID) async -> Date? { nil }
}

/// The accounts of this device by Google address, matched without case; never by row id.
public struct AccountLookup: Sendable {
    public let emailByID: [AccountID: String]
    public let idByEmail: [String: AccountID]

    public init(store: MailStore) throws {
        let accounts = try store.accounts()
        emailByID = Dictionary(accounts.map { ($0.id, $0.email.lowercased()) }, uniquingKeysWith: { first, _ in first })
        idByEmail = Dictionary(accounts.map { ($0.email.lowercased(), $0.id) }, uniquingKeysWith: { first, _ in first })
    }

    public var emails: Set<String> { Set(idByEmail.keys) }

    public func zone(for account: AccountID?) -> CloudZoneID? {
        guard let account else { return .app }
        return emailByID[account].map { CloudZoneID.account(email: $0) }
    }
}

enum RecordNames {
    static func make(_ prefix: String, _ syncID: String) -> String { prefix + syncID }

    static func syncID(_ id: CloudRecordID, prefix: String) -> String? {
        guard id.name.hasPrefix(prefix), id.name.count > prefix.count else { return nil }
        return String(id.name.dropFirst(prefix.count))
    }
}

extension Dictionary where Key == String, Value == CloudValue {
    func string(_ key: String) -> String? {
        if case .string(let value)? = self[key] { return value }
        return nil
    }

    func bool(_ key: String) -> Bool? {
        if case .bool(let value)? = self[key] { return value }
        return nil
    }

    func int(_ key: String) -> Int? {
        if case .int(let value)? = self[key] { return Int(value) }
        return nil
    }
}
