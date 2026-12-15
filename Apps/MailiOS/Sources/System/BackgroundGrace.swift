import Foundation
import SwiftUI
import UIKit

@MainActor
protocol BackgroundTimeHosting: AnyObject {
    func begin(expiration: @escaping @MainActor () -> Void) -> Int
    func end(_ token: Int)
}

@MainActor
final class UIKitBackgroundHost: BackgroundTimeHosting {
    func begin(expiration: @escaping @MainActor () -> Void) -> Int {
        UIApplication.shared.beginBackgroundTask(withName: "mail.flush") {
            MainActor.assumeIsolated { expiration() }
        }.rawValue
    }

    func end(_ token: Int) {
        UIApplication.shared.endBackgroundTask(UIBackgroundTaskIdentifier(rawValue: token))
    }
}

/// Keeps the process alive while the engine sends what is queued after the app goes to the background
@MainActor
final class BackgroundGrace {
    /// The engine's flush on entering the background is bounded at five seconds; this covers it with a margin
    static let hold: Duration = .seconds(6)

    private let host: any BackgroundTimeHosting
    private let wait: @Sendable (Duration) async -> Void
    private var token: Int?
    private(set) var release: Task<Void, Never>?

    init(host: any BackgroundTimeHosting, wait: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.host = host
        self.wait = wait
    }

    var isHolding: Bool { token != nil }

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .background: begin()
        case .active: end()
        default: break
        }
    }

    private func begin() {
        guard token == nil else { return }
        token = host.begin { [weak self] in self?.end() }
        let wait = self.wait
        release = Task { [weak self] in
            await wait(Self.hold)
            self?.end()
        }
    }

    private func end() {
        release?.cancel()
        release = nil
        guard let token else { return }
        self.token = nil
        host.end(token)
    }
}
