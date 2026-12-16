#if canImport(CloudKit) && DEBUG
import CloudKit
import Foundation
import Security

/// Debug-only check of a signed build: one throwaway CloudKit record in a test zone and one synchronizable keychain
/// item in the shared group. Started by the `--cloud-probe` launch argument; prints the results and exits.
public enum CloudProbe {
    public static let launchArgument = "--cloud-probe"
    public static let zoneName = "ProbeZone"
    public static let recordType = "ProbeRecord"
    public static let keychainService = "dev.openhuman.mail.cloud-probe.v1"

    public static func launchIfRequested(arguments: [String], gate: CloudAvailabilityGate = .live()) {
        guard arguments.contains(launchArgument) else { return }
        Task.detached {
            let passed = await run(gate: gate, entitlements: CloudEntitlements.current(), log: { print($0) })
            fflush(stdout)
            exit(passed ? 0 : 1)
        }
    }

    public static func run(gate: CloudAvailabilityGate, entitlements: CloudEntitlements,
                           log: @Sendable (String) -> Void) async -> Bool {
        var passed = true
        let availability = await gate.check()
        switch availability {
        case .available(let container): log("cloud: available (\(container))")
        case .unavailable(let reason):
            log("cloud: unavailable (\(reason.text))")
            passed = false
        }
        if case .available(let container) = availability {
            passed = await recordProbe(container: container, log: log) && passed
        } else {
            log("record: skipped")
        }
        if let group = entitlements.keychainGroups.first(where: { $0.hasSuffix("dev.openhuman.shared") })
            ?? entitlements.keychainGroups.first {
            passed = keychainProbe(group: group, log: log) && passed
        } else {
            log("keychain: skipped (no access group)")
            passed = false
        }
        log(passed ? "probe: passed" : "probe: failed")
        return passed
    }

    private static func recordProbe(container identifier: String, log: @Sendable (String) -> Void) async -> Bool {
        let database = CKContainer(identifier: identifier).privateCloudDatabase
        let zone = CKRecordZone(zoneName: zoneName)
        let id = CKRecord.ID(recordName: "probe-\(UUID().uuidString)", zoneID: zone.zoneID)
        var step = "zone"
        do {
            _ = try await database.save(zone)
            step = "save"
            let record = CKRecord(recordType: recordType, recordID: id)
            record["value"] = "probe" as CKRecordValue
            _ = try await database.save(record)
            step = "fetch"
            let fetched = try await database.record(for: id)
            let matches = fetched["value"] as? String == "probe"
            step = "delete"
            _ = try await database.deleteRecord(withID: id)
            _ = try? await database.deleteRecordZone(withID: zone.zoneID)
            log("record: save, fetch (\(matches ? "match" : "mismatch")), delete ok")
            return matches
        } catch {
            _ = try? await database.deleteRecord(withID: id)
            log("record: \(step) failed (\(error))")
            return false
        }
    }

    private static func keychainProbe(group: String, log: @Sendable (String) -> Void) -> Bool {
        let value = Data("probe".utf8)
        var base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: "probe",
            kSecAttrAccessGroup as String: group,
            kSecAttrSynchronizable as String: true,
            kSecUseDataProtectionKeychain as String: true,
        ]
        _ = SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = value
        let added = SecItemAdd(add as CFDictionary, nil)
        base[kSecReturnData as String] = true
        base[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let read = SecItemCopyMatching(base as CFDictionary, &result)
        let matches = (result as? Data) == value
        base.removeValue(forKey: kSecReturnData as String)
        base.removeValue(forKey: kSecMatchLimit as String)
        let deleted = SecItemDelete(base as CFDictionary)
        let ok = added == errSecSuccess && read == errSecSuccess && matches && deleted == errSecSuccess
        log("keychain: add \(added), read \(read) (\(matches ? "match" : "mismatch")), delete \(deleted) in \(group)")
        return ok
    }
}
#endif
