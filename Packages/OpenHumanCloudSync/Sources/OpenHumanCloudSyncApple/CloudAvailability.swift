#if canImport(CloudKit)
import CloudKit
import Foundation
#if os(macOS)
import Security
#endif

public enum CloudAccountState: Sendable, Equatable {
    case available, noAccount, restricted, couldNotDetermine, temporarilyUnavailable
}

public enum CloudUnavailableReason: Sendable, Equatable {
    case missingEntitlement, noAccount, restricted, accountUnknown, temporarilyUnavailable
    case failed(String)

    public var text: String {
        switch self {
        case .missingEntitlement: "This build isn't set up for iCloud."
        case .noAccount: "Sign in to iCloud in Settings."
        case .restricted: "iCloud is restricted on this device."
        case .accountUnknown: "The iCloud account couldn't be checked."
        case .temporarilyUnavailable: "iCloud is temporarily unavailable."
        case .failed(let detail): "iCloud check failed: \(detail)"
        }
    }
}

public enum CloudAvailability: Sendable, Equatable {
    case available(container: String)
    case unavailable(CloudUnavailableReason)

    public var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }
}

/// What the running process was signed with for iCloud: the container ids and the keychain access groups.
public struct CloudEntitlements: Sendable, Equatable {
    public var containerIdentifiers: [String]
    public var keychainGroups: [String]

    public init(containerIdentifiers: [String] = [], keychainGroups: [String] = []) {
        self.containerIdentifiers = containerIdentifiers
        self.keychainGroups = keychainGroups
    }

    public static let containerKey = "com.apple.developer.icloud-container-identifiers"
    public static let keychainGroupsKey = "keychain-access-groups"
    /// Info.plist keys the iPhone build fills only when its signing opts in to the iCloud entitlements.
    public static let infoContainerKey = "OHCloudContainer"
    public static let infoKeychainGroupKey = "OHCloudKeychainGroup"

    // Why: macOS can read the signed entitlements of its own process; iOS has no public API for that, so the
    // iPhone build declares them in Info.plist from the same build setting that selects the entitlements file
    public static func current(bundle: Bundle = .main) -> CloudEntitlements {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else { return CloudEntitlements() }
        func strings(_ key: String) -> [String] {
            (SecTaskCopyValueForEntitlement(task, key as CFString, nil) as? [String]) ?? []
        }
        return CloudEntitlements(containerIdentifiers: strings(containerKey), keychainGroups: strings(keychainGroupsKey))
        #else
        func value(_ key: String) -> [String] {
            guard let text = bundle.object(forInfoDictionaryKey: key) as? String, !text.isEmpty else { return [] }
            return [text]
        }
        return CloudEntitlements(containerIdentifiers: value(infoContainerKey), keychainGroups: value(infoKeychainGroupKey))
        #endif
    }
}

/// Names the iCloud account signed in on this device, as seen by one container. The name differs per account and
/// stays the same for an account, so a change means the device now belongs to another iCloud account.
public enum CloudAccountIdentity {
    public static func current(container: String) async throws -> String {
        try await CKContainer(identifier: container).userRecordID().recordName
    }
}

/// Reports whether iCloud may be used: the process has the container entitlement and the account is available.
/// Without the entitlement `CKContainer(identifier:)` traps, so it is never called then.
public struct CloudAvailabilityGate: Sendable {
    public typealias AccountState = @Sendable (_ container: String) async throws -> CloudAccountState

    private let entitlements: @Sendable () -> CloudEntitlements
    private let accountState: AccountState
    private let preferredContainer: String?

    public init(preferredContainer: String? = nil,
                entitlements: @escaping @Sendable () -> CloudEntitlements,
                accountState: @escaping AccountState) {
        self.preferredContainer = preferredContainer
        self.entitlements = entitlements
        self.accountState = accountState
    }

    public static func live(preferredContainer: String? = nil) -> CloudAvailabilityGate {
        CloudAvailabilityGate(preferredContainer: preferredContainer, entitlements: { CloudEntitlements.current() },
                              accountState: { identifier in
            switch try await CKContainer(identifier: identifier).accountStatus() {
            case .available: .available
            case .noAccount: .noAccount
            case .restricted: .restricted
            case .temporarilyUnavailable: .temporarilyUnavailable
            case .couldNotDetermine: .couldNotDetermine
            @unknown default: .couldNotDetermine
            }
        })
    }

    public func check() async -> CloudAvailability {
        let granted = entitlements().containerIdentifiers
        let container: String
        if let preferredContainer {
            guard granted.contains(preferredContainer) else { return .unavailable(.missingEntitlement) }
            container = preferredContainer
        } else {
            guard let first = granted.first else { return .unavailable(.missingEntitlement) }
            container = first
        }
        do {
            switch try await accountState(container) {
            case .available: return .available(container: container)
            case .noAccount: return .unavailable(.noAccount)
            case .restricted: return .unavailable(.restricted)
            case .couldNotDetermine: return .unavailable(.accountUnknown)
            case .temporarilyUnavailable: return .unavailable(.temporarilyUnavailable)
            }
        } catch {
            return .unavailable(.failed(String(describing: error)))
        }
    }
}
#endif
