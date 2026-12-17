import Foundation
import OpenHumanCloudSync
import Synchronization

/// What this device last agreed on with the engine, per record. A local edit is a difference between the store and
/// the ledger, so the adapters send only fields that changed here and never push stale local state over a newer
/// remote value. Applying a remote record stores what the store reads back, so it is not uploaded again.
///
/// The ledger belongs to one iCloud account. Selecting another account forgets every entry, so entering an account,
/// including one this device used before, is always a first contact: the cloud's values win and local values fill only
/// what it lacks. Nothing is read or written until an account is selected.
public final class AdapterLedger: Sendable {
    public enum State: String, Codable, Sendable {
        /// The store holds the record and the values below are what it showed last
        case synced
        /// The record arrived but cannot be applied yet. The values are the last agreement, if there was one, so a
        /// local edit or delete made meanwhile is still sent.
        case deferred
        /// The record was left out on purpose
        case ignored
    }

    public struct Entry: Codable, Sendable, Equatable {
        public var state: State
        public var values: [String: CloudValue]
        /// The lowercased address of the account the record belongs to
        public var email: String?
        /// Which copy of that account on this device the record was agreed with (`MailStore.accountInstances`). A
        /// different value means the account was removed since: the entry is forgotten and never becomes a delete.
        public var instance: String?
        /// Applied without a part that was missing; applied again on every pass until it is complete
        public var retry: Bool?
        /// The local item this record stands for when it is kept under another id
        public var alias: String?

        public init(state: State, values: [String: CloudValue] = [:], email: String? = nil, instance: String? = nil,
                    retry: Bool = false, alias: CloudRecordID? = nil) {
            self.state = state
            self.values = values
            self.email = email
            self.instance = instance
            self.retry = retry ? true : nil
            self.alias = alias?.description
        }

        /// True when this device and the cloud agreed on the record at least once
        public var hasBaseline: Bool {
            switch state {
            case .synced, .ignored: return true
            case .deferred: return !values.isEmpty
            }
        }

        public var needsRetry: Bool { retry == true }
    }

    private struct Stored: Codable {
        /// The iCloud account the entries were agreed with, nil before one was selected
        var account: String?
        var entries: [String: Entry] = [:]
    }

    private let state: Mutex<Stored>
    private let url: URL?

    /// `url` nil keeps the ledger in memory. A ledger that cannot be read starts empty: every record is then met as at
    /// first contact, where the cloud's values win and only fields the cloud lacks are sent.
    public init(url: URL? = nil) {
        self.url = url
        var stored = Stored()
        if let url, let data = try? Data(contentsOf: url), let decoded = try? JSONDecoder().decode(Stored.self, from: data) {
            stored = decoded
        }
        state = Mutex(stored)
    }

    // Why: values agreed with another account (or with this one before the device left it) say nothing about what this
    // account holds now; sent as edits they would overwrite it
    /// Makes `account` the one the entries belong to. Entries agreed with any other account are forgotten.
    public func select(account: String) {
        let changed = state.withLock { stored -> Bool in
            guard stored.account != account else { return false }
            stored.account = account
            stored.entries = [:]
            return true
        }
        if changed { save() }
    }

    /// The iCloud account whose entries are current, nil before one was selected
    public var account: String? { state.withLock { $0.account } }

    public func entry(_ id: CloudRecordID) -> Entry? {
        state.withLock { $0.entries[id.description] }
    }

    public func set(_ id: CloudRecordID, _ entry: Entry) {
        state.withLock { $0.entries[id.description] = entry }
    }

    public func remove(_ id: CloudRecordID) {
        state.withLock { _ = $0.entries.removeValue(forKey: id.description) }
    }

    public func remove(key: String) {
        state.withLock { _ = $0.entries.removeValue(forKey: key) }
    }

    public func ids() -> [String] {
        state.withLock { Array($0.entries.keys) }
    }

    public func entries() -> [String: Entry] {
        state.withLock { $0.entries }
    }

    public var isEmpty: Bool { state.withLock { $0.entries.isEmpty } }

    /// Forgets every entry; the selected account stays
    public func clear() {
        state.withLock { $0.entries = [:] }
        save()
    }

    public func save() {
        guard let url else { return }
        let stored = state.withLock { $0 }
        guard let data = try? JSONEncoder().encode(stored) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    /// The record id an entry key names
    static func id(forKey key: String) -> CloudRecordID? {
        guard let slash = key.firstIndex(of: "/") else { return nil }
        return CloudRecordID(zone: CloudZoneID(String(key[..<slash])), name: String(key[key.index(after: slash)...]))
    }
}

/// Runs one critical section at a time, in arrival order, across suspension points.
final class AsyncLock: Sendable {
    private struct State {
        var busy = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let state = Mutex(State())

    func acquire() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let proceed = state.withLock { state -> Bool in
                if state.busy {
                    state.waiters.append(continuation)
                    return false
                }
                state.busy = true
                return true
            }
            if proceed { continuation.resume() }
        }
    }

    func release() {
        let next = state.withLock { state -> CheckedContinuation<Void, Never>? in
            if state.waiters.isEmpty {
                state.busy = false
                return nil
            }
            return state.waiters.removeFirst()
        }
        next?.resume()
    }
}
