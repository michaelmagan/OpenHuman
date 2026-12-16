import Foundation
import MailModel
import OpenHumanCore
import Testing
@testable import MailFeatures

// Finds every settings key the code defines by scanning the sources, so a new key cannot ship without a
// sync decision in `SyncedSettings`.
struct SettingKeyScan {
    struct Found: Hashable {
        let key: String
        let file: String
        // The definition declares a per-account scope
        let accountScoped: Bool
    }

    let found: [Found]

    static let shared = SettingKeyScan.run()

    static func run() -> SettingKeyScan {
        let root = repositoryRoot()
        var sources: [(path: String, text: String)] = []
        for folder in ["Packages", "Apps"] {
            let base = root.appendingPathComponent(folder)
            guard let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil,
                                                              options: [.skipsHiddenFiles]) else { continue }
            for case let url as URL in walker {
                let relative = String(url.path.dropFirst(root.path.count + 1))
                let parts = relative.split(separator: "/")
                if parts.contains("Tests") || parts.contains(".build") || parts.contains("checkouts") || parts.contains("DerivedData") {
                    walker.skipDescendants()
                    continue
                }
                guard url.pathExtension == "swift", let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                sources.append((relative, text))
            }
        }

        var found: Set<Found> = []
        for (path, text) in sources {
            // Mail store keys: AppSettingKey(name: "x", ...), SettingKey(name: "x", ...), .init(name: "x", defaultValue:)
            for match in matches(#"(?:SettingKey(?:<[^()]*>)?|\.init)\(\s*name:\s*"([^"]+)"\s*,\s*(?:scope:\s*([^,]+?),\s*)?defaultValue:"#, in: text) {
                found.insert(Found(key: match[1], file: path, accountScoped: match[2].contains("account")))
            }
            // Store key names kept as string constants in the store package
            if path.contains("OpenHumanStore/Sources") {
                for match in matches(#"static let (?:\w*Key|key)\s*=\s*"([^"]+)""#, in: text) {
                    found.insert(Found(key: match[1], file: path, accountScoped: false))
                }
            }
            // Key names that reference a constant, such as `name: BlockSettingNames.rules`
            for match in matches(#"SettingKey(?:<[^()]*>)?\(\s*name:\s*([A-Z]\w*)\.(\w+)"#, in: text) {
                if let value = constant(match[2], in: match[1], sources: sources) {
                    found.insert(Found(key: value, file: path, accountScoped: false))
                }
            }
            // UserDefaults keys
            guard text.contains("UserDefaults") || text.contains("AppStorage") else { continue }
            for match in matches(#"static let (?:\w*Key|key|\w*Argument)\s*=\s*"([^"]+)""#, in: text) {
                found.insert(Found(key: match[1], file: path, accountScoped: false))
            }
            for match in matches(#"static func \w*[kK]ey\([^)]*\)\s*->\s*String\s*\{[^"]*"([^"]*)""#, in: text) {
                found.insert(Found(key: interpolationsAsWildcards(match[1]), file: path, accountScoped: false))
            }
            for match in matches(#"forKey:\s*"([^"]+)""#, in: text) {
                found.insert(Found(key: interpolationsAsWildcards(match[1]), file: path, accountScoped: false))
            }
        }
        return SettingKeyScan(found: found.sorted { ($0.key, $0.file) < ($1.key, $1.file) })
    }

    var keys: [String] { Array(Set(found.map(\.key))).sorted() }

    // Capture groups of every match; a group that did not take part is the empty string
    private static func matches(_ pattern: String, in text: String) -> [[String]] {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        let whole = NSRange(text.startIndex..., in: text)
        return expression.matches(in: text, range: whole).map { match in
            (0..<match.numberOfRanges).map { index in
                Range(match.range(at: index), in: text).map { String(text[$0]) } ?? ""
            }
        }
    }

    private static func interpolationsAsWildcards(_ literal: String) -> String {
        literal.replacingOccurrences(of: #"\\\((?:[^()]|\([^()]*\))*\)"#, with: "*", options: .regularExpression)
    }

    // The string value of `static let <member> = "..."` declared in `enum|struct|class <type>`
    private static func constant(_ member: String, in type: String, sources: [(path: String, text: String)]) -> String? {
        for (_, text) in sources {
            guard let start = text.range(of: #"(?:enum|struct|class) \#(type)\b[^{]*\{"#, options: .regularExpression) else { continue }
            let body = String(text[start.upperBound...].prefix(4_000))
            if let match = matches(#"static let \#(member)\s*=\s*"([^"]+)""#, in: body).first { return match[1] }
        }
        return nil
    }

    private static func repositoryRoot(file: StaticString = #filePath) -> URL {
        var url = URL(fileURLWithPath: "\(file)").deletingLastPathComponent()
        while url.path != "/" {
            let manager = FileManager.default
            if manager.fileExists(atPath: url.appendingPathComponent("Packages").path),
               manager.fileExists(atPath: url.appendingPathComponent("Apps").path) { return url }
            url.deleteLastPathComponent()
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    }
}

struct SyncedSettingsClassificationTests {
    @Test func scanFindsTheKnownKeys() {
        let keys = Set(SettingKeyScan.shared.keys)
        // Store settings, a constant-named key, a UserDefaults key and a key family built at run time
        for known in ["undo_send_seconds", "block.rules", "dev.openhuman.mail.keymap.v1", "feature.*.enabled", "compose.reply_from"] {
            #expect(keys.contains(known), "scan no longer finds \(known); the key patterns need updating")
        }
        #expect(keys.count > 100)
    }

    @Test func everyKeyInTheCodeIsClassified() {
        let missing = SettingKeyScan.shared.found.filter { SyncedSettings.rule(forKey: $0.key) == nil }
        let list = missing.map { "\($0.key)  (\($0.file))" }.joined(separator: "\n")
        #expect(missing.isEmpty, "Settings keys with no row in SyncedSettings; classify each as synced or device-local:\n\(list)")
    }

    @Test func noRowIsStale() {
        let keys = SettingKeyScan.shared.keys
        let stale = SyncedSettings.rules.filter { rule in !keys.contains { rule.matches($0) } }.map(\.key)
        #expect(stale.isEmpty, "Rows with no matching key in the code: \(stale)")
    }

    @Test func rowsAreUniqueAndConsistent() {
        let all = SyncedSettings.rules
        #expect(Set(all.map(\.key)).count == all.count, "a key is listed twice")
        for rule in all {
            switch rule.syncClass {
            case .synced:
                #expect(rule.merge == .lastWriterWinsPerField, "\(rule.key)")
                #expect(rule.reason == nil, "\(rule.key)")
                #expect(!rule.isPattern, "\(rule.key): a synced key must be exact")
            case .deviceLocal:
                #expect(rule.merge == .none, "\(rule.key)")
                #expect(rule.reason != nil, "\(rule.key): say why it stays on the device")
            }
        }
        #expect(!SyncedSettings.syncedRules.isEmpty && SyncedSettings.syncedRules.allSatisfy(\.isSynced))
        #expect(SyncedSettings.deviceLocalRules.allSatisfy { !$0.isSynced })
    }

    @Test func accountScopedKeysInTheCodeAreAccountScopedInTheTable() {
        for item in SettingKeyScan.shared.found where item.accountScoped {
            let rule = SyncedSettings.rule(forKey: item.key)
            #expect(rule?.scope == .account, "\(item.key) is per account in \(item.file)")
        }
    }

    @Test func aiAndSecretKeysNeverSync() {
        for rule in SyncedSettings.syncedRules {
            for prefix in ["ai.", "classification.", "oauth.", "calendar.client_key", "cli.", "privacy."] {
                #expect(!rule.key.hasPrefix(prefix), "\(rule.key) must stay on the device")
            }
            #expect(rule.storage != .userDefaults(suite: "dev.openhuman.mail.ai"), "\(rule.key)")
        }
        #expect(SyncedSettings.rule(forKey: "settings.v1")?.reason == .aiRelated)
        #expect(SyncedSettings.rule(forKey: "classification.key_salt")?.isSynced == false)
    }

    @Test func settingsBundleKeysAreSynced() {
        for key in SyncedSettings.settingsBundleKeys {
            #expect(SyncedSettings.rule(forKey: key)?.isSynced == true, "\(key)")
        }
    }

    @Test func patternRowsMatchGeneratedKeys() {
        #expect(SyncedSettings.rule(forKey: "feature.spotlight.enabled")?.key == "feature.*.enabled")
        #expect(SyncedSettings.rule(forKey: "notifications.newMail.7")?.key == "notifications.newMail.*")
        #expect(SyncedSettings.rule(forKey: "signin.browser.abcdef")?.isSynced == false)
        #expect(SyncedSettings.rule(forKey: "not.a.key") == nil)
    }
}

struct SyncedSettingsRecordNameTests {
    private let accounts = SyncedAccountDirectory(accounts: [
        Account(id: AccountID(3), email: "Me@Example.com", displayName: nil, alias: nil, health: .active),
        Account(id: AccountID(9), email: "work@example.com", displayName: nil, alias: nil, health: .active),
    ])

    @Test func globalRecordName() throws {
        let rule = try #require(SyncedSettings.rule(forKey: "undo_send_seconds"))
        #expect(SyncedSettings.recordName(for: rule) == "global/undo_send_seconds")
    }

    @Test func accountRecordNameUsesLowercasedEmailNotRowID() throws {
        let rule = try #require(SyncedSettings.rule(forKey: "remote_images"))
        #expect(accounts.recordName(for: rule, account: AccountID(3)) == "account/me@example.com/remote_images")
        #expect(accounts.recordName(for: rule, account: AccountID(404)) == nil)
        #expect(SyncedSettings.recordName(for: rule) == nil)
        #expect(accounts.account(forEmail: "WORK@example.com") == AccountID(9))
    }

    @Test func deviceLocalKeysHaveNoRecord() throws {
        let rule = try #require(SyncedSettings.rule(forKey: "dev.openhuman.mail.keymap.v1"))
        #expect(SyncedSettings.recordName(for: rule) == nil)
    }

    @Test func recordNamesRoundTrip() throws {
        let global = try #require(SyncedSettings.parseRecordName("global/undo_send_seconds"))
        #expect(global.scope == .global && global.accountEmail == nil && global.key == "undo_send_seconds")
        let account = try #require(SyncedSettings.parseRecordName("account/me@example.com/search.saved"))
        #expect(account.scope == .account && account.accountEmail == "me@example.com" && account.key == "search.saved")
        #expect(SyncedSettings.parseRecordName("account/me@example.com") == nil)
        #expect(SyncedSettings.parseRecordName("other/x") == nil)
    }
}

struct SettingsStoreTests {
    private func makeStore() -> (SettingsStore, ScopedDefaults) {
        let defaults = ScopedDefaults("openhuman.test.syncedsettings")
        return (SettingsStore(defaults: defaults, center: NotificationCenter()), defaults)
    }

    @Test func exposesOnlySyncedDefaultsKeys() throws {
        let (store, _) = makeStore()
        #expect(store.keys.contains("compose.auto_lists"))
        #expect(!store.keys.contains("dev.openhuman.mail.keymap.v1"))
        #expect(!store.keys.contains("undo_send_seconds"))
        #expect(throws: SettingsStoreError.notSynced("dev.openhuman.mail.keymap.v1")) {
            try store.write(.data(Data()), forKey: "dev.openhuman.mail.keymap.v1")
        }
    }

    @Test func readsAndWritesTypedValues() throws {
        let (store, defaults) = makeStore()
        #expect(try store.value(forKey: "compose.auto_lists") == nil)
        try store.write(.bool(false), forKey: "compose.auto_lists")
        #expect(try store.value(forKey: "compose.auto_lists") == .bool(false))
        #expect(defaults.object(forKey: "compose.auto_lists") as? Bool == false)
        try store.write(nil, forKey: "compose.auto_lists")
        #expect(defaults.object(forKey: "compose.auto_lists") == nil)
        #expect(throws: SettingsStoreError.typeMismatch("compose.auto_lists")) {
            try store.write(.string("x"), forKey: "compose.auto_lists")
        }
    }

    @Test func localWritesAreReportedAndAppliedChangesAreNot() async throws {
        let (store, _) = makeStore()
        var iterator = store.changes().makeAsyncIterator()
        try store.apply(.bool(false), forKey: "compose.auto_lists")
        store.reconcile()
        try store.write(.string("small"), forKey: "compose.pasted_image_size")
        let first = await iterator.next()
        #expect(first == SettingsStoreChange(key: "compose.pasted_image_size", value: .string("small")))
        #expect(try store.value(forKey: "compose.auto_lists") == .bool(false))
    }

    @Test func reconcileReportsEditsMadeOutsideTheStore() async throws {
        let (store, defaults) = makeStore()
        var iterator = store.changes().makeAsyncIterator()
        defaults.set(false, forKey: "unsubscribe.offerCleanup")
        defaults.set(true, forKey: "inbox.swipe.leading")
        store.reconcile()
        let first = await iterator.next()
        #expect(first == SettingsStoreChange(key: "unsubscribe.offerCleanup", value: .bool(false)))
        defaults.removeObject(forKey: "unsubscribe.offerCleanup")
        store.reconcile()
        let second = await iterator.next()
        #expect(second == SettingsStoreChange(key: "unsubscribe.offerCleanup", value: nil))
    }
}
