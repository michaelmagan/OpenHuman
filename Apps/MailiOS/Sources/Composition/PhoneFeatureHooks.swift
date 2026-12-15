import Foundation
import MailFeatures
import OpenHumanGmail
import OpenHumanStore
import SwiftUI

/// The seams through which features join the app without editing the composition root, the app scene or
/// the shell. The composition root, `MailiOSApp` and `PhoneShell` call these functions; each forwards to one
/// feature enum (`CalendarFeature`, `CloudSyncFeature`, `SystemFeature`). Those enums start as no-ops in
/// `Sources/Placeholders/*Feature.swift`; the feature's implementation replaces that file with the real implementation and
/// keeps the signatures.
@MainActor
enum PhoneFeatureHooks {
    /// The phone currently on screen, for hooks that run outside a view (scene phase, URLs)
    private(set) static weak var activePhone: PhoneMail?

    /// Building the live backend. `store` and `directory` are the opened mail store and its directory.
    static func liveBackendBuilt(store: MailStore, directory: URL, environment: [String: String]) {
        CloudSyncFeature.configure(store: store, directory: directory, environment: environment)
    }

    static func calendarTokenStore(environment: [String: String], directory: URL) -> (any TokenStore)? {
        CalendarFeature.tokenStore(environment: environment, directory: directory)
    }

    static var systemPlatform: (@MainActor () -> SystemPlatform)? { SystemFeature.platform }

    /// The mail screen is up. Features register their models in `phone.services` here.
    static func mailReady(_ phone: PhoneMail) {
        activePhone = phone
        CalendarFeature.mailReady(phone)
        CloudSyncFeature.mailReady(phone)
        SystemFeature.mailReady(phone)
    }

    static func scenePhaseChanged(_ phase: ScenePhase) {
        CalendarFeature.scenePhaseChanged(phase, phone: activePhone)
        CloudSyncFeature.scenePhaseChanged(phase, phone: activePhone)
        SystemFeature.scenePhaseChanged(phase, phone: activePhone)
    }

    /// Returns true when a feature consumed the URL (`mailto:`, a deep link, a share-extension hand-off).
    @discardableResult
    static func open(_ url: URL) -> Bool {
        SystemFeature.open(url, phone: activePhone)
    }
}
