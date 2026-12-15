import Foundation
import OpenHumanGmail
import SwiftUI

// Placeholder. Replace this file with the real implementation; keep the type names, initializers and signatures.
@MainActor
enum CalendarFeature {
    /// Token store for the Calendar grant, passed to `LiveAccountManager.Dependencies.calendarTokenStore`
    nonisolated static func tokenStore(environment: [String: String], directory: URL) -> (any TokenStore)? { nil }
    static func mailReady(_ phone: PhoneMail) {}
    /// Flush held calendar writes on `.background` (`prepareForQuit`)
    static func scenePhaseChanged(_ phase: ScenePhase, phone: PhoneMail?) {}
}
