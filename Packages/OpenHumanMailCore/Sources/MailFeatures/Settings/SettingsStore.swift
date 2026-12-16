import Foundation
import Synchronization

// A value of a synced UserDefaults setting, in a form a sync adapter can compare, encode and apply
public enum SettingValue: Sendable, Equatable {
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case stringList([String])
    case data(Data)
}

public struct SettingsStoreChange: Sendable, Equatable {
    public let key: String
    // Nil when the setting was removed
    public let value: SettingValue?

    public init(key: String, value: SettingValue?) {
        self.key = key
        self.value = value
    }
}

public enum SettingsStoreError: Error, Equatable {
    // The key is device-local, unknown, or not held in this defaults domain
    case notSynced(String)
    case typeMismatch(String)
}

// A thin, allowlist-checked view of the synced settings kept in one UserDefaults domain.
// Adapters read and write through it and observe changes; it never touches device-local keys.
//
// - `apply` is for a change that arrived from another device. It updates the snapshot first, so the change
//   it causes is not reported back.
// - `write` is for a local edit routed through the store. It reports the change.
// - Edits made elsewhere in the app, or by other tooling, are found by `reconcile`, which also runs on
//   every `UserDefaults.didChangeNotification` for this domain. Call it once at launch to pick up edits made
//   while the app was not running.
public final class SettingsStore: @unchecked Sendable {
    private struct ObserverToken: @unchecked Sendable {
        let object: any NSObjectProtocol
    }

    private struct State {
        var snapshot: [String: SettingValue] = [:]
        var listeners: [UInt64: AsyncStream<SettingsStoreChange>.Continuation] = [:]
        var nextListener: UInt64 = 0
        var observer: ObserverToken?
    }

    private let defaults: UserDefaults
    private let center: NotificationCenter
    private let rules: [String: SettingRule]
    private let state = Mutex(State())

    // `suite` names the domain `defaults` stands for (nil: the standard domain); only synced keys of that
    // domain are exposed.
    public init(defaults: UserDefaults, suite: String? = nil, center: NotificationCenter = .default) {
        self.defaults = defaults
        self.center = center
        var table: [String: SettingRule] = [:]
        for rule in SyncedSettings.syncedRules where !rule.isPattern && rule.storage == .userDefaults(suite: suite) {
            table[rule.key] = rule
        }
        rules = table
        let initial = Self.readAll(table, from: defaults)
        let token = center.addObserver(forName: UserDefaults.didChangeNotification, object: defaults, queue: nil) { [weak self] _ in
            self?.reconcile()
        }
        state.withLock {
            $0.snapshot = initial
            $0.observer = ObserverToken(object: token)
        }
    }

    deinit {
        let (observer, listeners) = state.withLock { ($0.observer, $0.listeners) }
        if let observer { center.removeObserver(observer.object) }
        for continuation in listeners.values { continuation.finish() }
    }

    public var keys: [String] { rules.keys.sorted() }

    public func value(forKey key: String) throws -> SettingValue? {
        let rule = try self.rule(key)
        return Self.read(rule, from: defaults)
    }

    // Apply a change received from another device. Not reported by `changes()`.
    public func apply(_ value: SettingValue?, forKey key: String) throws {
        let rule = try self.rule(key)
        try Self.validate(value, for: rule)
        state.withLock { $0.snapshot[key] = value }
        Self.write(value, for: rule, to: defaults)
    }

    // Write a local edit and report it to observers
    public func write(_ value: SettingValue?, forKey key: String) throws {
        let rule = try self.rule(key)
        try Self.validate(value, for: rule)
        let changed = state.withLock { state -> [AsyncStream<SettingsStoreChange>.Continuation]? in
            guard state.snapshot[key] != value else { return nil }
            state.snapshot[key] = value
            return Array(state.listeners.values)
        }
        Self.write(value, for: rule, to: defaults)
        for continuation in changed ?? [] { continuation.yield(SettingsStoreChange(key: key, value: value)) }
    }

    // Report every synced key whose stored value differs from the last value this store saw
    public func reconcile() {
        let current = Self.readAll(rules, from: defaults)
        let (changes, listeners) = state.withLock { state -> ([SettingsStoreChange], [AsyncStream<SettingsStoreChange>.Continuation]) in
            var found: [SettingsStoreChange] = []
            for key in rules.keys.sorted() where state.snapshot[key] != current[key] {
                found.append(SettingsStoreChange(key: key, value: current[key]))
            }
            state.snapshot = current
            return (found, Array(state.listeners.values))
        }
        for change in changes {
            for continuation in listeners { continuation.yield(change) }
        }
    }

    // Changes made by this process through `write`, or found by `reconcile`
    public func changes() -> AsyncStream<SettingsStoreChange> {
        let (stream, continuation) = AsyncStream<SettingsStoreChange>.makeStream(bufferingPolicy: .unbounded)
        let id = state.withLock { state -> UInt64 in
            state.nextListener += 1
            state.listeners[state.nextListener] = continuation
            return state.nextListener
        }
        continuation.onTermination = { [weak self] _ in
            _ = self?.state.withLock { $0.listeners.removeValue(forKey: id) }
        }
        return stream
    }

    private func rule(_ key: String) throws -> SettingRule {
        guard let rule = rules[key] else { throw SettingsStoreError.notSynced(key) }
        return rule
    }

    private static func readAll(_ rules: [String: SettingRule], from defaults: UserDefaults) -> [String: SettingValue] {
        var result: [String: SettingValue] = [:]
        for (key, rule) in rules {
            if let value = read(rule, from: defaults) { result[key] = value }
        }
        return result
    }

    private static func read(_ rule: SettingRule, from defaults: UserDefaults) -> SettingValue? {
        guard defaults.object(forKey: rule.key) != nil else { return nil }
        switch rule.type {
        case .bool: return (defaults.object(forKey: rule.key) as? Bool).map(SettingValue.bool)
        case .int: return (defaults.object(forKey: rule.key) as? Int).map(SettingValue.int)
        case .double: return (defaults.object(forKey: rule.key) as? Double).map(SettingValue.double)
        case .string: return defaults.string(forKey: rule.key).map(SettingValue.string)
        case .stringList: return defaults.stringArray(forKey: rule.key).map(SettingValue.stringList)
        case .json: return defaults.data(forKey: rule.key).map(SettingValue.data)
        }
    }

    private static func write(_ value: SettingValue?, for rule: SettingRule, to defaults: UserDefaults) {
        guard let value else {
            defaults.removeObject(forKey: rule.key)
            return
        }
        switch value {
        case .bool(let v): defaults.set(v, forKey: rule.key)
        case .int(let v): defaults.set(v, forKey: rule.key)
        case .double(let v): defaults.set(v, forKey: rule.key)
        case .string(let v): defaults.set(v, forKey: rule.key)
        case .stringList(let v): defaults.set(v, forKey: rule.key)
        case .data(let v): defaults.set(v, forKey: rule.key)
        }
    }

    private static func validate(_ value: SettingValue?, for rule: SettingRule) throws {
        guard let value else { return }
        let ok: Bool
        switch (value, rule.type) {
        case (.bool, .bool), (.int, .int), (.double, .double), (.string, .string), (.stringList, .stringList), (.data, .json):
            ok = true
        default:
            ok = false
        }
        if !ok { throw SettingsStoreError.typeMismatch(rule.key) }
    }
}
