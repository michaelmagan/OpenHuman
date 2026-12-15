import Foundation
import OpenHumanStore
import SwiftUI

// Placeholder. Replace this file with the real implementation; keep the type names, initializers and signatures.
@MainActor
enum CloudSyncFeature {
    /// Build the sync service next to the opened store (no-op without the iCloud entitlement)
    static func configure(store: MailStore, directory: URL, environment: [String: String]) {}
    static func mailReady(_ phone: PhoneMail) {}
    static func scenePhaseChanged(_ phase: ScenePhase, phone: PhoneMail?) {}
}
