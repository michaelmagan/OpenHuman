import Foundation
import MailFeatures
import OpenHumanCloudSyncAdapters
import OpenHumanStore
import SwiftUI

/// iCloud sync of splits, importance rules, snippets and settings with the Mac. Without the iCloud entitlement, or
/// without an iCloud account, the service is a no-op that reports why; nothing from CloudKit is created then.
@MainActor
enum CloudSyncFeature {
    private(set) static var handle: CloudSyncHandle?

    /// What a Settings page reads and acts on; nil until the store is open (and in a test host)
    static var status: ICloudStatus? { handle?.status }

    /// Build the sync service next to the opened store (no-op without the iCloud entitlement). A developer test home
    /// never syncs: its made-up data must not reach the iCloud account of the person running it.
    static func configure(store: MailStore, directory: URL, environment: [String: String]) {
        guard handle == nil, environment["XCTestConfigurationFilePath"] == nil, BuildFlavor.home(environment) == nil else {
            return
        }
        let setup = CloudSyncSetup(store: store, directory: directory, userDefaults: [nil: SettingsStore(defaults: .standard)])
        handle = CloudSyncBootstrap.start(setup)
    }

    static func mailReady(_ phone: PhoneMail) {}

    static func scenePhaseChanged(_ phase: ScenePhase, phone: PhoneMail?) {
        guard let handle else { return }
        switch phase {
        case .active: Task { await handle.appDidBecomeActive() }
        case .background: Task { await handle.appDidEnterBackground() }
        default: break
        }
    }

    /// One pass inside the time a background refresh was granted
    static func backgroundSync() async {
        await handle?.backgroundRefresh()
    }
}
