import Foundation
import MailFeatures
import MailModel
import UIKit
@preconcurrency import UserNotifications

/// The app icon badge: the unread count the shared badge model computes
@MainActor
final class AppBadge: DockBadging {
    private let apply: @MainActor (Int) -> Void
    private let changed: @MainActor () -> Void

    /// `changed` runs after each badge update; the widgets are brought up to date there
    init(apply: @escaping @MainActor (Int) -> Void = AppBadge.setSystemBadge,
         changed: @escaping @MainActor () -> Void = { SystemFeature.widgetsChanged() }) {
        self.apply = apply
        self.changed = changed
    }

    func setBadge(_ label: String) {
        apply(Self.count(for: label))
        changed()
    }

    /// The shared model labels counts as "12" or "999+" and clears with an empty label
    nonisolated static func count(for label: String) -> Int {
        Int(label.filter(\.isNumber)) ?? 0
    }

    static func setSystemBadge(_ count: Int) {
        Task { try? await UNUserNotificationCenter.current().setBadgeCount(count) }
    }
}

@MainActor
final class PhoneURLOpener: URLOpening {
    func open(_ url: URL) {
        UIApplication.shared.open(url)
    }
}

// The phone has no login items
@MainActor
final class NoLoginItem: LoginItemControlling {
    func status() -> LoginItemStatus { .notFound }
    func register() throws {}
    func unregister() throws {}
    func openSystemSettings() {}
}

extension SystemPlatform {
    @MainActor
    static func phone(notifier: any SystemNotifying, spotlight: any SpotlightIndexing,
                      dock: any DockBadging = AppBadge()) -> SystemPlatform {
        var platform = SystemPlatform(
            notifier: notifier, dock: dock, loginItem: NoLoginItem(), urlOpener: PhoneURLOpener(), spotlight: spotlight,
            isAppActive: { UIApplication.shared.applicationState == .active },
            openNotificationSettings: {
                if let url = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(url) }
            })
        platform.copyToClipboard = { UIPasteboard.general.string = $0 }
        platform.currentFocusFilter = { await MailFocusFilter.currentState() }
        platform.confirmDomainWideRule = { await PhoneDomainRuleAsker.shared.ask($0) }
        return platform
    }
}
