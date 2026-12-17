import Foundation
import MailFeatures
import MailTheme
import OpenHumanCloudSync
import OpenHumanCore
import OpenHumanStore

/// The settings that follow the user, exactly the keys `SyncedSettings` marks as synced. A key that is device-local,
/// unknown or from a newer version is never read, written or applied here.
///
/// Settings kept in the mail store go through its settings API. Settings kept in UserDefaults go through
/// `SettingsStore`, whose `apply` does not report the change back. A record is `global/<key>` or
/// `account/<address>/<key>`; an unset setting has no record.
///
/// - A single value travels in one field, `v`, and the last writer wins.
/// - A list (VIP senders, block rules, saved searches, allowed senders and every string list) is a set of entries:
///   one field per entry, `e.<identity>`, each with its own clock. Entries two devices add at the same time both
///   stay; removing an entry clears its field, which reaches the other devices; the record itself is never deleted.
///   An entry is identified by its `id`, by its kind and value, or by its whole content.
/// - A dictionary (reader colour overrides) is one field per key, `k.<key>`, in the same way.
///
/// Two lists name splits by local id; they travel as split sync ids. An entry naming a split this device does not
/// have yet is left out here (it stays in the cloud) and the record is applied again on every pass, so the entry lands
/// once its split arrives.
public struct SettingsAdapter: CloudAdapter {
    public static let type = CloudRecordType("Setting", policy: .perField)
    static let valueField = "v"
    static let entryPrefix = "e."
    static let keyPrefix = "k."
    static let splitReferenceKeys: Set<String> = ["split.hide_when_empty", "split.also_show_in_inbox"]
    static let jsonListKeys: Set<String> = ["block.rules", "search.saved"]
    static let jsonMapKeys: Set<String> = ["reader.color_overrides"]

    enum Shape: Equatable {
        case single, list, map
    }

    private let store: MailStore
    private let userDefaults: [String?: SettingsStore]
    private let knownThemeIDs: @Sendable () -> Set<String>
    private let rules: [SettingRule]

    /// `userDefaults` has one `SettingsStore` per defaults domain (`nil` is the standard domain).
    /// `knownThemeIDs` lists the themes installed on this device; the built-in themes are always known.
    public init(store: MailStore, userDefaults: [String?: SettingsStore] = [:],
                knownThemeIDs: @escaping @Sendable () -> Set<String> = { [] }) {
        self.store = store
        self.userDefaults = userDefaults
        self.knownThemeIDs = knownThemeIDs
        rules = SyncedSettings.syncedRules.filter { $0.isSynced && !$0.isPattern }
    }

    static func shape(of rule: SettingRule) -> Shape {
        if rule.type == .stringList || jsonListKeys.contains(rule.key) { return .list }
        if jsonMapKeys.contains(rule.key) { return .map }
        return .single
    }

    public var recordTypes: [CloudRecordType] { [Self.type] }

    public func owns(_ id: CloudRecordID) -> Bool {
        id.name.hasPrefix("global/") || id.name.hasPrefix("account/")
    }

    public func typeName(for id: CloudRecordID) -> String { Self.type.name }

    public func accountEmail(of id: CloudRecordID, values: [String: CloudValue]) -> String? {
        SyncedSettings.parseRecordName(id.name)?.accountEmail?.lowercased()
    }

    // Only settings kept in the mail store know when they changed; one kept in UserDefaults does not
    public func modifiedAt(_ id: CloudRecordID) async -> Date? {
        guard let parsed = SyncedSettings.parseRecordName(id.name), let rule = SyncedSettings.rule(forKey: parsed.key),
              case .mailStore = rule.storage else { return nil }
        switch rule.scope {
        case .global:
            return try? store.settingUpdatedAt(key: rule.key, scope: .global)
        case .account:
            guard let email = parsed.accountEmail?.lowercased(),
                  let account = (try? AccountLookup(store: store))?.idByEmail[email] else { return nil }
            return try? store.settingUpdatedAt(key: rule.key, scope: .account(account))
        }
    }

    public func absenceMeansDeletion(_ id: CloudRecordID, last: [String: CloudValue]) async -> Bool {
        guard let email = SyncedSettings.parseRecordName(id.name)?.accountEmail else { return true }
        guard let accounts = try? AccountLookup(store: store) else { return false }
        return accounts.idByEmail[email.lowercased()] != nil
    }

    public func deletesByField(_ id: CloudRecordID) -> Bool {
        guard let parsed = SyncedSettings.parseRecordName(id.name), let rule = SyncedSettings.rule(forKey: parsed.key) else {
            return false
        }
        return Self.shape(of: rule) != .single
    }

    /// Every new account hides its Calendar split when empty; that entry is a seed
    public func seedValues(for id: CloudRecordID) async -> [String: CloudValue]? {
        guard let parsed = SyncedSettings.parseRecordName(id.name), parsed.key == SettingKey<[String]>.hideSplitWhenEmpty.name,
              let email = parsed.accountEmail?.lowercased() else { return nil }
        let calendar = DefaultSplits.syncID(accountEmail: email, kind: .calendar)
        return [Self.entryPrefix + calendar: .string(calendar)]
    }

    // MARK: Reading

    public func snapshot() async throws -> [CloudRecordID: [String: CloudValue]] {
        let accounts = try AccountLookup(store: store)
        var splitSyncIDs: [AccountID: [SplitID: String]] = [:]
        var out: [CloudRecordID: [String: CloudValue]] = [:]
        for rule in rules {
            switch rule.scope {
            case .global:
                guard let name = SyncedSettings.recordName(for: rule) else { continue }
                let id = CloudRecordID(zone: .app, name: name)
                guard id.isValid, let value = try read(rule, scope: .global) else { continue }
                out[id] = Self.fields(rule, value)
            case .account:
                for (account, email) in accounts.emailByID {
                    guard let name = SyncedSettings.recordName(for: rule, accountEmail: email) else { continue }
                    let id = CloudRecordID(zone: .account(email: email), name: name)
                    guard id.isValid, let value = try read(rule, scope: .account(account)) else { continue }
                    var mapped = value
                    if Self.splitReferenceKeys.contains(rule.key) {
                        let syncIDs = try splitSyncIDs[account] ?? store.splitSyncIDs(account: account)
                        splitSyncIDs[account] = syncIDs
                        mapped = Self.mapStrings(value) { syncIDs[SplitID($0)] ?? $0 }
                    }
                    out[id] = Self.fields(rule, mapped)
                }
            }
        }
        return out
    }

    public func snapshot(of id: CloudRecordID) async throws -> [String: CloudValue]? {
        guard let parsed = SyncedSettings.parseRecordName(id.name), let rule = SyncedSettings.rule(forKey: parsed.key),
              rule.isSynced, !rule.isPattern, rule.scope == parsed.scope else { return nil }
        switch rule.scope {
        case .global:
            guard id.zone == .app, let value = try read(rule, scope: .global) else { return nil }
            return Self.fields(rule, value)
        case .account:
            guard let email = parsed.accountEmail?.lowercased(), id.zone == .account(email: email),
                  let account = try AccountLookup(store: store).idByEmail[email],
                  var value = try read(rule, scope: .account(account)) else { return nil }
            if Self.splitReferenceKeys.contains(rule.key) {
                let syncIDs = try store.splitSyncIDs(account: account)
                value = Self.mapStrings(value) { syncIDs[SplitID($0)] ?? $0 }
            }
            return Self.fields(rule, value)
        }
    }

    private func read(_ rule: SettingRule, scope: SettingScope) throws -> CloudValue? {
        switch rule.storage {
        case .mailStore:
            let key = SettingKey<SettingJSON?>(name: rule.key, defaultValue: nil, isSafetyKey: false)
            guard let json = try store.setting(key, scope: scope), json != .null else { return nil }
            return json.cloudValue
        case .userDefaults(let suite):
            guard let defaults = userDefaults[suite], let value = try defaults.value(forKey: rule.key) else { return nil }
            return Self.cloudValue(value)
        }
    }

    // MARK: Applying

    public func apply(_ id: CloudRecordID, values: [String: CloudValue]?, context: AdapterContext) async throws -> ApplyResult {
        guard let parsed = SyncedSettings.parseRecordName(id.name), let rule = SyncedSettings.rule(forKey: parsed.key),
              rule.isSynced, !rule.isPattern, rule.scope == parsed.scope else { return ApplyResult(.ignored) }
        var scope = SettingScope.global
        if rule.scope == .account {
            guard let email = parsed.accountEmail else { return ApplyResult(.ignored) }
            guard let local = try AccountLookup(store: store).idByEmail[email.lowercased()] else { return ApplyResult(.deferred) }
            scope = .account(local)
        }
        var unresolved = false
        switch Self.shape(of: rule) {
        case .single:
            var value = values?[Self.valueField]
            if value == .null { value = nil }
            if let current = value, rule.key == UserDefaultsThemePreferencesStore.key {
                value = themeWithKnownIDs(current)
            }
            try write(rule, scope: scope, value: value)
        case .list:
            guard let values else {
                try write(rule, scope: scope, value: nil)
                return ApplyResult(.applied)
            }
            var entries: [String: CloudValue] = [:]
            for (field, item) in values where field.hasPrefix(Self.entryPrefix) && item != .null {
                var local = item
                if Self.splitReferenceKeys.contains(rule.key) {
                    // Why: an entry naming a split that is not here is left out rather than holding the whole list back;
                    // the record is applied again until the split arrives
                    guard case .string(let syncID) = item else { continue }
                    guard let split = try store.splitID(syncID: syncID) else {
                        unresolved = true
                        continue
                    }
                    local = .string(split.rawValue)
                }
                entries[Self.identity(local)] = local
            }
            // Entries already here keep their order; new ones follow in a fixed order
            var ordered: [CloudValue] = []
            if case .array(let current)? = try read(rule, scope: scope) {
                for item in current {
                    if let kept = entries.removeValue(forKey: Self.identity(item)) { ordered.append(kept) }
                }
            }
            ordered += entries.sorted { $0.key < $1.key }.map(\.value)
            try write(rule, scope: scope, value: .array(ordered))
        case .map:
            guard let values else {
                try write(rule, scope: scope, value: nil)
                return ApplyResult(.applied)
            }
            var object: [String: CloudValue] = [:]
            for (field, item) in values where field.hasPrefix(Self.keyPrefix) && item != .null {
                object[String(field.dropFirst(Self.keyPrefix.count))] = item
            }
            try write(rule, scope: scope, value: .object(object))
        }
        return ApplyResult(.applied, retry: unresolved)
    }

    // Why: an unchanged write would still wake the local-change scan, and a record that is applied on every pass would
    // then keep passes running
    private func write(_ rule: SettingRule, scope: SettingScope, value: CloudValue?) throws {
        if try read(rule, scope: scope) == value { return }
        switch rule.storage {
        case .mailStore:
            let key = SettingKey<SettingJSON?>(name: rule.key, defaultValue: nil, isSafetyKey: false)
            let json: SettingJSON? = value.map(SettingJSON.init)
            try store.setSetting(key, json, scope: scope)
        case .userDefaults(let suite):
            guard let defaults = userDefaults[suite] else { return }
            try defaults.apply(try Self.settingValue(value, as: rule), forKey: rule.key)
        }
    }

    // A custom theme the receiving device does not have falls back to the default theme of that appearance
    private func themeWithKnownIDs(_ value: CloudValue) -> CloudValue {
        guard case .data(let data) = value, var preferences = try? JSONDecoder().decode(ThemePreferences.self, from: data) else {
            return value
        }
        let known = knownThemeIDs().union([BuiltinThemeID.base, BuiltinThemeID.light, BuiltinThemeID.dark, BuiltinThemeID.paper,
                                           BuiltinThemeID.midnight, BuiltinThemeID.systemLight, BuiltinThemeID.systemDark])
        let fallback = ThemePreferences()
        var changed = false
        if !known.contains(preferences.lightThemeID) {
            preferences.lightThemeID = fallback.lightThemeID
            changed = true
        }
        if !known.contains(preferences.darkThemeID) {
            preferences.darkThemeID = fallback.darkThemeID
            changed = true
        }
        guard changed, let encoded = try? JSONEncoder().encode(preferences) else { return value }
        return .data(encoded)
    }

    // MARK: Conversion

    /// The record fields of a setting's local value
    static func fields(_ rule: SettingRule, _ value: CloudValue) -> [String: CloudValue] {
        switch shape(of: rule) {
        case .single:
            return [valueField: value]
        case .list:
            guard case .array(let items) = value else { return [:] }
            var out: [String: CloudValue] = [:]
            for item in items { out[entryPrefix + identity(item)] = item }
            return out
        case .map:
            guard case .object(let object) = value else { return [:] }
            var out: [String: CloudValue] = [:]
            for (key, item) in object { out[keyPrefix + key] = item }
            return out
        }
    }

    /// What makes two list entries the same entry: an `id`, else a kind and value, else the whole content
    static func identity(_ item: CloudValue) -> String {
        switch item {
        case .string(let text):
            return text
        case .object(let fields):
            if case .string(let id)? = fields["id"] { return "id:" + id }
            if case .string(let kind)? = fields["kind"], case .string(let value)? = fields["value"] { return kind + ":" + value }
            return canonical(item)
        default:
            return canonical(item)
        }
    }

    private static func canonical(_ item: CloudValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(item) else { return "" }
        return "c:" + String(decoding: data, as: UTF8.self)
    }

    private static func mapStrings(_ value: CloudValue, _ transform: (String) -> String) -> CloudValue {
        guard case .array(let items) = value else { return value }
        return .array(items.map { item in
            if case .string(let text) = item { return .string(transform(text)) }
            return item
        })
    }

    private static func cloudValue(_ value: SettingValue) -> CloudValue {
        switch value {
        case .bool(let value): return .bool(value)
        case .int(let value): return .int(Int64(value))
        case .double(let value): return .double(value)
        case .string(let value): return .string(value)
        case .stringList(let value): return .array(value.map(CloudValue.string))
        case .data(let value): return .data(value)
        }
    }

    private static func settingValue(_ value: CloudValue?, as rule: SettingRule) throws -> SettingValue? {
        guard let value else { return nil }
        switch (rule.type, value) {
        case (.bool, .bool(let flag)): return .bool(flag)
        case (.int, .int(let number)): return .int(Int(number))
        case (.double, .double(let number)): return .double(number)
        case (.double, .int(let number)): return .double(Double(number))
        case (.string, .string(let text)): return .string(text)
        case (.stringList, .array(let items)):
            return .stringList(items.compactMap { item in
                if case .string(let text) = item { return text }
                return nil
            })
        case (.json, .data(let data)): return .data(data)
        default: throw CloudAdapterError.malformedRecord(rule.key)
        }
    }
}
