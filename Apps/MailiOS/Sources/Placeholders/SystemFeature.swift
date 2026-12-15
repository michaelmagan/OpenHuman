import Foundation
import MailFeatures
import SwiftUI

// Placeholder. Replace this file with the real implementation; keep the type names, initializers and signatures.
@MainActor
enum SystemFeature {
    /// The `SystemPlatform` factory handed to `AppModel(live:platform:)` (notifications, badge, Spotlight)
    static var platform: (@MainActor () -> SystemPlatform)? { nil }
    static func mailReady(_ phone: PhoneMail) {}
    static func scenePhaseChanged(_ phase: ScenePhase, phone: PhoneMail?) {}
    static func open(_ url: URL, phone: PhoneMail?) -> Bool { false }
}
