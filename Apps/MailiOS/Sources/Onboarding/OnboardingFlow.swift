import Foundation
import Observation

/// What the first-run flow remembers between launches.
struct PhoneOnboardingState: Codable, Equatable, Sendable {
    var completed = false
}

protocol PhoneOnboardingStoring: AnyObject {
    func load() -> PhoneOnboardingState
    func save(_ state: PhoneOnboardingState)
}

final class InMemoryPhoneOnboardingStore: PhoneOnboardingStoring {
    private var state: PhoneOnboardingState
    init(_ state: PhoneOnboardingState = PhoneOnboardingState()) { self.state = state }
    func load() -> PhoneOnboardingState { state }
    func save(_ state: PhoneOnboardingState) { self.state = state }
}

final class UserDefaultsPhoneOnboardingStore: PhoneOnboardingStoring {
    static let key = "phone.onboarding.v1"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func load() -> PhoneOnboardingState {
        guard let data = defaults.data(forKey: Self.key),
              let state = try? JSONDecoder().decode(PhoneOnboardingState.self, from: data) else { return PhoneOnboardingState() }
        return state
    }

    func save(_ state: PhoneOnboardingState) {
        if let data = try? JSONEncoder().encode(state) { defaults.set(data, forKey: Self.key) }
    }
}

enum TourStep: Int, CaseIterable, Hashable {
    case welcome, swipe, hold, select, splits, permissions

    var title: String {
        switch self {
        case .welcome: "Welcome"
        case .swipe: "Swipe"
        case .hold: "Press and hold"
        case .select: "Select several"
        case .splits: "Splits"
        case .permissions: "Allow access"
        }
    }

    var line: String {
        switch self {
        case .welcome: "Clear your inbox fast. Four quick gestures."
        case .swipe: "Swipe left to mark done. Swipe right to be reminded."
        case .hold: "Press and hold a conversation for star, read, trash and more."
        case .select: "Tap Select, then pick conversations to act on together."
        case .splits: "Swipe the strip at the bottom to move between your splits."
        case .permissions: "All optional. Change them any time in Settings."
        }
    }

    var symbol: String {
        switch self {
        case .welcome: "envelope.open"
        case .swipe: "arrow.left.arrow.right"
        case .hold: "hand.tap"
        case .select: "checkmark.circle"
        case .splits: "rectangle.split.3x1"
        case .permissions: "bell.badge"
        }
    }
}

/// Step state of the welcome tour. Finishing or skipping marks it complete; neither ever blocks the app.
@MainActor @Observable
final class OnboardingFlow {
    let steps: [TourStep]
    private(set) var index = 0
    private(set) var isFinished = false
    @ObservationIgnored private let store: any PhoneOnboardingStoring

    init(store: any PhoneOnboardingStoring, steps: [TourStep] = TourStep.allCases) {
        self.store = store
        self.steps = steps.isEmpty ? [.welcome] : steps
    }

    var step: TourStep { steps[index] }
    var isFirst: Bool { index == 0 }
    var isLast: Bool { index == steps.count - 1 }
    var canGoBack: Bool { !isFirst }
    var progress: Double { Double(index + 1) / Double(steps.count) }

    func next() {
        if isLast { finish() } else { index += 1 }
    }

    func back() {
        if index > 0 { index -= 1 }
    }

    func go(to newIndex: Int) {
        guard steps.indices.contains(newIndex) else { return }
        index = newIndex
    }

    func skip() { finish() }

    func finish() {
        guard !isFinished else { return }
        isFinished = true
        var state = store.load()
        state.completed = true
        store.save(state)
    }

    /// Whether the tour should open by itself: once, on a live account, never in sample-data mode.
    static func shouldPresentOnFirstRun(store: any PhoneOnboardingStoring, isFake: Bool) -> Bool {
        !isFake && !store.load().completed
    }
}
