import CoreSpotlight
import Foundation
import MailFeatures
import MailSystem
import OpenHumanMailLive
import SwiftUI
import UIKit

/// The phone's system integration: notifications, badge, background refresh, deep links and Spotlight.
/// `PhoneFeatureHooks` and `MailiOSApp` call these entry points.
@MainActor
enum SystemFeature {
    static let grace = BackgroundGrace(host: UIKitBackgroundHost())
    private(set) static var background: BackgroundRefresh?

    static var isTestHost: Bool { ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil }

    /// The `SystemPlatform` factory handed to `AppModel(live:platform:)` (notifications, badge, Spotlight)
    static var platform: (@MainActor () -> SystemPlatform)? {
        guard !isTestHost else { return nil }
        return { SystemPlatform.phone(notifier: SystemNotificationCenter(), spotlight: CoreSpotlightIndex()) }
    }

    /// Called from `MailiOSApp.init`, before the app finishes launching: background tasks must be registered by then,
    /// and the notification delegate must be set so a tapped notification reaches the app that it launched.
    static func appLaunched() {
        guard !isTestHost else { return }
        // Why: a launch for a background task has no scene, so the engine would otherwise start as if the app were in use
        if UIApplication.shared.applicationState == .background, ScenePhaseRelay.shared.phase == nil {
            ScenePhaseRelay.shared.changed(to: .background)
        }
        _ = MailiOSApp.app
        let refresh = BackgroundRefresh(scheduler: SystemBackgroundScheduler(),
                                        bundleID: Bundle.main.bundleIdentifier ?? "dev.openhuman.mail.ios",
                                        work: LiveBackgroundWork.run)
        refresh.register()
        background = refresh
    }

    static func mailReady(_ phone: PhoneMail) {
        guard !isTestHost else { return }
        let system = phone.environment.system
        system.startUnsubscribe()
        Task { _ = await system.notifications?.requestPermissionIfNeeded() }
    }

    static func scenePhaseChanged(_ phase: ScenePhase, phone: PhoneMail?) {
        grace.scenePhaseChanged(phase)
        if phase == .background { background?.schedule() }
    }

    /// Returns true when the URL is a Mail link (`openhuman:`) or a `mailto:` address
    static func open(_ url: URL, phone: PhoneMail?) -> Bool {
        guard PhoneDeepLinks.handles(url) else { return false }
        PhoneDeepLinks.follow(url, with: MailiOSApp.app.deepLinks)
        return true
    }

    /// A tap on a Spotlight result opens its conversation
    static func continueSpotlight(_ activity: NSUserActivity) {
        guard let identifier = PhoneDeepLinks.spotlightIdentifier(from: activity.userInfo) else { return }
        let intents = MailiOSApp.app.intents
        Task { try? await intents.openThread(identifier) }
    }
}

enum PhoneDeepLinks {
    static func handles(_ url: URL) -> Bool {
        switch url.scheme?.lowercased() {
        case "openhuman", "mailto": true
        default: false
        }
    }

    @discardableResult
    @MainActor static func follow(_ url: URL, with links: DeepLinkRouter) -> DeepLinkRouter.Result {
        links.handle(url)
    }

    static func spotlightIdentifier(from userInfo: [AnyHashable: Any]?) -> String? {
        userInfo?[CSSearchableItemActivityIdentifier] as? String
    }
}
