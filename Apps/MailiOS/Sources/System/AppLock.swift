import Foundation
import LocalAuthentication
import Observation
import SwiftUI
import UIKit

/// How long the app may stay in the background before it asks again.
enum AppLockDelay: Int, CaseIterable, Identifiable, Sendable {
    case immediately = 0
    case oneMinute = 60
    case fiveMinutes = 300
    case fifteenMinutes = 900

    var id: Int { rawValue }
    var seconds: TimeInterval { TimeInterval(rawValue) }

    var title: String {
        switch self {
        case .immediately: "Immediately"
        case .oneMinute: "After 1 minute"
        case .fiveMinutes: "After 5 minutes"
        case .fifteenMinutes: "After 15 minutes"
        }
    }
}

/// Face ID, Touch ID or the device passcode.
protocol DeviceAuthenticating: Sendable {
    func canAuthenticate() -> Bool
    func authenticate(reason: String) async -> Bool
}

struct LocalAuthenticator: DeviceAuthenticating {
    func canAuthenticate() -> Bool {
        var error: NSError?
        return LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
    }

    func authenticate(reason: String) async -> Bool {
        let context = LAContext()
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }
}

/// The app lock: when it is on, the app is covered at launch and when it returns from the background after the
/// chosen delay, until the device owner authenticates.
@MainActor @Observable
final class AppLockModel {
    static let shared = AppLockModel()
    static let enabledKey = "privacy.appLock"
    static let delayKey = "privacy.appLock.delay"

    private(set) var isEnabled: Bool
    private(set) var delay: AppLockDelay
    private(set) var isLocked: Bool
    private(set) var phase: ScenePhase = .active
    private(set) var isAuthenticating = false
    private(set) var message: String?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let authenticator: any DeviceAuthenticating
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var backgroundedAt: Date?

    init(defaults: UserDefaults = .standard, authenticator: any DeviceAuthenticating = LocalAuthenticator(),
         now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.authenticator = authenticator
        self.now = now
        let enabled = defaults.bool(forKey: Self.enabledKey)
        isEnabled = enabled
        isLocked = enabled
        delay = AppLockDelay(rawValue: defaults.integer(forKey: Self.delayKey)) ?? .immediately
    }

    /// Whether the lock screen (or, while the app is not active, a blank shield) hides the mail.
    var isCovered: Bool { isEnabled && (isLocked || phase != .active) }

    func scenePhaseChanged(_ phase: ScenePhase) {
        self.phase = phase
        guard isEnabled else {
            backgroundedAt = nil
            return
        }
        switch phase {
        case .background:
            if backgroundedAt == nil { backgroundedAt = now() }
        case .active:
            guard let left = backgroundedAt else { return }
            backgroundedAt = nil
            if now().timeIntervalSince(left) >= delay.seconds { isLocked = true }
        default:
            break
        }
    }

    func setDelay(_ value: AppLockDelay) {
        delay = value
        defaults.set(value.rawValue, forKey: Self.delayKey)
    }

    /// Turning the lock on or off asks for authentication first, so a borrowed unlocked phone cannot change it.
    func setEnabled(_ on: Bool) async {
        message = nil
        guard on != isEnabled else { return }
        guard authenticator.canAuthenticate() else {
            message = "Set a passcode in iOS Settings first."
            return
        }
        guard await authenticator.authenticate(reason: on ? "Turn on the app lock" : "Turn off the app lock") else {
            message = "Not changed."
            return
        }
        isEnabled = on
        isLocked = false
        backgroundedAt = nil
        defaults.set(on, forKey: Self.enabledKey)
        // Why: the widgets must stop showing subjects as soon as the lock is on
        SystemFeature.widgetsChanged()
    }

    func unlock() async {
        guard isLocked, !isAuthenticating else { return }
        isAuthenticating = true
        let succeeded = await authenticator.authenticate(reason: "Unlock your mail")
        isAuthenticating = false
        if succeeded { isLocked = false }
    }
}

/// What covers the mail while the lock is up.
struct AppLockOverlay: View {
    let lock: AppLockModel
    @Environment(\.touch) private var theme

    var body: some View {
        ZStack {
            theme.window.ignoresSafeArea()
            if lock.isLocked {
                VStack(spacing: theme.tokens.space4) {
                    Image(systemName: "lock.fill")
                        .font(.system(.largeTitle))
                        .foregroundStyle(theme.textSecondary)
                        .accessibilityHidden(true)
                    Text("Locked")
                        .font(theme.title)
                        .foregroundStyle(theme.textPrimary)
                    Button("Unlock") { Task { await lock.unlock() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(lock.isAuthenticating)
                        .accessibilityIdentifier("appLock.unlock")
                }
            }
        }
        .accessibilityAddTraits(.isModal)
        .task(id: "\(lock.isLocked)-\(lock.phase == .active)") {
            if lock.isLocked, lock.phase == .active { await lock.unlock() }
        }
    }
}

/// Shows the overlay in a window above everything, so it also covers sheets and the composer.
@MainActor
final class AppLockWindow {
    private var window: UIWindow?

    func update(covered: Bool, lock: AppLockModel) {
        if covered {
            guard window == nil,
                  let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            let host = UIHostingController(rootView: AppLockOverlay(lock: lock).phoneThemed(by: MailiOSApp.themes))
            host.view.backgroundColor = .clear
            let created = UIWindow(windowScene: scene)
            created.windowLevel = .alert + 1
            created.rootViewController = host
            created.isHidden = false
            window = created
        } else if let window {
            window.isHidden = true
            self.window = nil
        }
    }
}
