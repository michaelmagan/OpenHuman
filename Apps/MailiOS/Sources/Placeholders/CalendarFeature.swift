import Foundation
import MailFeatures
import OpenHumanGmail
import OpenHumanGmailApple
import SwiftUI
import UIKit

/// Joins the calendar to the phone through `PhoneFeatureHooks`: the Calendar grant's token store, the models the
/// calendar screens share, and the flush of held writes when the app leaves the foreground.
@MainActor
enum CalendarFeature {
    /// Token store for the Calendar grant, passed to `LiveAccountManager.Dependencies.calendarTokenStore`.
    /// The grant has its own Keychain service and is never created at sign-in.
    nonisolated static func tokenStore(environment: [String: String], directory: URL) -> (any TokenStore)? {
        tokenStore(arguments: ProcessInfo.processInfo.arguments)
    }

    nonisolated static func tokenStore(arguments: [String]) -> (any TokenStore)? {
        #if DEBUG || OH_DEV_TOOLS
        guard !CalendarEnvironment.usesFakeCalendar(arguments) else { return nil }
        #endif
        return KeychainTokenStore(service: GoogleCalendarAuth.keychainService, label: GoogleCalendarAuth.keychainLabel)
    }

    static func mailReady(_ phone: PhoneMail) {
        _ = PhoneCalendarConnection.model(for: phone)
    }

    /// Flush held calendar writes on `.background` (`prepareForQuit`)
    static func scenePhaseChanged(_ phase: ScenePhase, phone: PhoneMail?) {
        guard phase == .background, let environment = phone?.environment else { return }
        let window = environment.calendarWindowIfStarted
        let sidebar = environment.calendarSidebarIfStarted
        let invites = environment.invitesIfStarted
        guard window?.hasQuitWork == true || sidebar?.hasQuitWork == true || invites?.hasQuitWork == true else { return }
        // Why: iOS suspends the process soon after `.background`; the assertion lets a held write finish
        let assertion = BackgroundAssertion(name: "Calendar writes")
        Task { @MainActor in
            await window?.prepareForQuit()
            await sidebar?.prepareForQuit()
            await invites?.prepareForQuit()
            assertion.end()
        }
    }
}

@MainActor
private final class BackgroundAssertion {
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    init(name: String) {
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in self?.end() }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
