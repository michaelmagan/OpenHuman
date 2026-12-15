import AuthenticationServices
import Foundation
import OpenHumanCore
import OpenHumanGmail
import OpenHumanGmailApple
import Synchronization
import UIKit

final class PhoneWebSignIn: ExternalBrowser, Sendable {
    static let fallbackScheme = "dev.openhuman.mail.ios"

    static func callbackScheme(bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> String {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty else { return fallbackScheme }
        return bundleIdentifier.lowercased()
    }

    let callbackScheme: String
    var completionURL: URL { URL(string: callbackScheme + "://signed-in")! }

    private let current = Mutex<PhoneLoopbackReceiver?>(nil)
    private let presenter: SessionPresenter

    @MainActor init(callbackScheme: String = PhoneWebSignIn.callbackScheme()) {
        self.callbackScheme = callbackScheme
        presenter = SessionPresenter()
    }

    func makeReceiver() -> any LoopbackRedirectReceiver {
        let receiver = PhoneLoopbackReceiver(inner: NWLoopbackReceiver(completionRedirect: completionURL)) {
            [weak self] id in
            guard let self else { return }
            self.current.withLock { if $0?.id == id { $0 = nil } }
            Task { @MainActor in self.presenter.receiverStopped(id) }
        }
        current.withLock { $0 = receiver }
        return receiver
    }

    func open(_ url: URL) async throws {
        guard GoogleConsentLink.isValid(url) else {
            Log(.oauth).error("sign-in page refused: not Google's consent page")
            throw SystemBrowserError.unsupportedURL
        }
        let receiver = current.withLock { $0 }
        try await present(url, receiver: receiver)
    }

    @MainActor private func present(_ url: URL, receiver: PhoneLoopbackReceiver?) throws {
        try presenter.present(url, scheme: callbackScheme, receiver: receiver)
    }
}

@MainActor
private final class SessionPresenter {
    @MainActor private final class Anchor: NSObject, ASWebAuthenticationPresentationContextProviding {
        func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
            return scene?.keyWindow ?? scene?.windows.first ?? ASPresentationAnchor()
        }
    }

    private var session: ASWebAuthenticationSession?
    private var anchor: Anchor?
    private var receiverID: UUID?
    private var background: UIBackgroundTaskIdentifier = .invalid
    private var generation = 0

    func present(_ url: URL, scheme: String, receiver: PhoneLoopbackReceiver?) throws {
        finish()
        generation += 1
        let mine = generation
        let session = Self.makeSession(url: url, scheme: scheme) { [weak self] failed in
            Task { @MainActor in
                if failed { receiver?.cancelWait() }
                guard let self, self.generation == mine else { return }
                self.finish()
            }
        }
        let anchor = Anchor()
        session.presentationContextProvider = anchor
        session.prefersEphemeralWebBrowserSession = false
        self.session = session
        self.anchor = anchor
        receiverID = receiver?.id
        // Why: a short trip to another app for 2-step verification must not suspend the process and drop the listener
        background = UIApplication.shared.beginBackgroundTask(withName: "Google sign-in") { [weak self] in
            self?.endBackground()
        }
        guard session.start() else {
            Log(.oauth).error("the sign-in sheet did not start")
            finish()
            throw SystemBrowserError.couldNotOpen
        }
    }

    // Why: the system calls the handler from outside the main actor, so it is built where no actor is assumed
    private nonisolated static func makeSession(url: URL, scheme: String,
                                                completion: @escaping @Sendable (Bool) -> Void)
        -> ASWebAuthenticationSession {
        ASWebAuthenticationSession(url: url, callback: .customScheme(scheme)) { _, error in
            completion(error != nil)
        }
    }

    func receiverStopped(_ id: UUID) {
        guard receiverID == id else { return }
        finish()
    }

    private func finish() {
        let old = session
        session = nil
        anchor = nil
        receiverID = nil
        endBackground()
        generation += 1
        old?.cancel()
    }

    private func endBackground() {
        guard background != .invalid else { return }
        UIApplication.shared.endBackgroundTask(background)
        background = .invalid
    }
}

final class PhoneLoopbackReceiver: LoopbackRedirectReceiver, Sendable {
    let id = UUID()
    private let inner: any LoopbackRedirectReceiver
    private let onStop: @Sendable (UUID) -> Void
    private let cancelled: AsyncStream<Void>
    private let cancelSignal: AsyncStream<Void>.Continuation

    init(inner: any LoopbackRedirectReceiver, onStop: @escaping @Sendable (UUID) -> Void) {
        self.inner = inner
        self.onStop = onStop
        (cancelled, cancelSignal) = AsyncStream<Void>.makeStream()
    }

    func start() async throws -> URL { try await inner.start() }

    func expectState(_ state: String) async { await inner.expectState(state) }

    func waitForCallback(timeout: Duration, successHTML: String) async throws -> URLComponents {
        let inner = self.inner, cancelled = self.cancelled
        return try await withThrowingTaskGroup(of: URLComponents.self) { group in
            group.addTask { try await inner.waitForCallback(timeout: timeout, successHTML: successHTML) }
            group.addTask {
                for await _ in cancelled { throw OAuthError.cancelled }
                try Task.checkCancellation()
                throw OAuthError.cancelled
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw OAuthError.cancelled }
            return first
        }
    }

    func stop() async {
        await inner.stop()
        cancelSignal.finish()
        onStop(id)
    }

    func cancelWait() { cancelSignal.yield(()) }
}
