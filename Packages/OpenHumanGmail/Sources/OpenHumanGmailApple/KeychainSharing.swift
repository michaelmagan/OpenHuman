import Foundation
#if os(macOS)
import Security
#endif

public enum KeychainSharing {
    public static let infoKey = "OHKeychainAccessGroup"
    // Why: the iPhone build names the group under this key; it is empty unless that build is signed for iCloud
    public static let cloudInfoKey = "OHCloudKeychainGroup"
    public static let groupName = "dev.openhuman.shared"

    // Why: a build without the setting, or with it unexpanded, keeps the default group instead of failing every write
    public static func configuredAccessGroup(_ info: [String: Any]? = Bundle.main.infoDictionary) -> String? {
        for key in [infoKey, cloudInfoKey] {
            guard let raw = info?[key] as? String else { continue }
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if isAccessGroup(value) { return value }
        }
        return nil
    }

    // Why: a group the signature does not grant refuses every shared write, so it is used only when it is available.
    // `entitledGroups` returns the groups this process is signed for, or nil where the platform cannot be asked
    // (iOS: the build setting is empty unless the build is signed for the group). Injectable for tests.
    public static func availableAccessGroup(info: [String: Any]? = Bundle.main.infoDictionary,
                                            entitledGroups: () -> [String]? = currentEntitledGroups) -> String? {
        guard let group = configuredAccessGroup(info) else { return nil }
        guard let entitled = entitledGroups() else { return group }
        return entitled.contains(group) ? group : nil
    }

    public static func currentEntitledGroups() -> [String]? {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "keychain-access-groups" as CFString, nil) else { return [] }
        return value as? [String] ?? []
        #else
        return nil
        #endif
    }

    static func isAccessGroup(_ value: String) -> Bool {
        guard value.count <= 128, let dot = value.firstIndex(of: ".") else { return false }
        let team = value[..<dot]
        let name = value[value.index(after: dot)...]
        guard team.count == 10, team.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }),
              !name.isEmpty, name.first != ".", name.last != "." else { return false }
        return name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }
    }
}
