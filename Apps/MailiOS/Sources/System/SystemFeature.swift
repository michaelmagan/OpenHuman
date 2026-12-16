import CoreSpotlight
import Foundation
import MailFeatures
import MailModel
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
    static let sharePickup = SharePickup()
    private(set) static var widgetPublisher: WidgetPublisher?
    private static var widgetEnvironment: ObjectIdentifier?
    private static var pendingWidgetLink: WidgetDeepLink?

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
        widgets(for: phone.environment).schedule()
        sharePickup.enqueueWaiting()
        drainShares(phone)
        if let link = pendingWidgetLink {
            pendingWidgetLink = nil
            follow(link, phone: phone)
        }
    }

    /// The publisher for the widget snapshot, made once per mail environment
    static func widgets(for environment: AppEnvironment) -> WidgetPublisher {
        if let widgetPublisher, widgetEnvironment == ObjectIdentifier(environment) { return widgetPublisher }
        let made = WidgetPublisher.live(environment: environment)
        widgetPublisher = made
        widgetEnvironment = ObjectIdentifier(environment)
        return made
    }

    /// The badge, a sync or the app lock changed what the widgets show
    static func widgetsChanged() {
        widgetPublisher?.schedule()
    }

    /// Opens drafts for the shares that wait. When accounts are not loaded yet, tries again once they are.
    static func drainShares(_ phone: PhoneMail?) {
        guard let phone, !sharePickup.queue.isEmpty else { return }
        if phone.canOpenDraft {
            sharePickup.drain(into: phone)
        } else {
            Task { @MainActor in
                await PhoneObservation.wait(for: { phone.canOpenDraft })
                sharePickup.drain(into: phone)
            }
        }
    }

    static func follow(_ link: WidgetDeepLink, phone: PhoneMail) {
        switch link {
        case .calendar:
            phone.present(.calendar)
        case .reminders:
            phone.go(to: .system(.reminders))
        case .inbox(let account, let split):
            if let account, let state = phone.router.accounts.first(where: { $0.account.email == account }) {
                phone.router.switchAccount(to: state.id)
            }
            phone.go(to: split.map { MailLocation.split(SplitKey($0)) } ?? phone.active?.firstTab ?? .system(.inbox))
        }
    }

    static func scenePhaseChanged(_ phase: ScenePhase, phone: PhoneMail?) {
        grace.scenePhaseChanged(phase)
        if phase == .background {
            background?.schedule()
            if let publisher = widgetPublisher { Task { await publisher.publishNow() } }
        }
        if phase == .active {
            sharePickup.enqueueWaiting()
            drainShares(phone)
            widgetsChanged()
        }
    }

    /// Returns true when the URL is a Mail link (`openhuman:`) or a `mailto:` address
    static func open(_ url: URL, phone: PhoneMail?) -> Bool {
        // The share extension's hand-off and the widgets' taps are the app's own; the link router does not parse them
        if ShareLink.carriesShare(url) {
            if let id = ShareLink.shareID(from: url) {
                sharePickup.enqueue(id)
                drainShares(phone)
            }
            return true
        }
        if let link = WidgetDeepLink(url: url) {
            if let phone, phone.router.accountsLoaded { follow(link, phone: phone) } else { pendingWidgetLink = link }
            return true
        }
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
