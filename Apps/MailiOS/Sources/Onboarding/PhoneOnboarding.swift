import Foundation

/// Entry points of the welcome flow.
@MainActor
enum PhoneOnboarding {
    static var store: any PhoneOnboardingStoring = UserDefaultsPhoneOnboardingStore()

    /// Opens the tour once on a live account. The shell calls this when the mail screen is up.
    static func presentIfFirstRun(_ phone: PhoneMail) {
        guard OnboardingFlow.shouldPresentOnFirstRun(store: store, isFake: phone.environment.isFake),
              phone.sheet == nil else { return }
        phone.present(.welcomeTour)
    }

    static func permissions(for phone: PhoneMail) -> any PhonePermissionsPort {
        phone.services.resolve(PhonePermissionsPort.self) ?? SystemPhonePermissions()
    }
}
