import Foundation
import OpenHumanGmail
import OpenHumanGmailApple
import Synchronization
import Testing
@testable import OpenHumanMail

private final class InnerReceiver: LoopbackRedirectReceiver {
    let stops = Mutex(0)

    func start() async throws -> URL { URL(string: "http://127.0.0.1:1/oauth2callback")! }

    func waitForCallback(timeout: Duration, successHTML: String) async throws -> URLComponents {
        try await Task.sleep(for: .seconds(3600))
        throw OAuthError.timedOut
    }

    func stop() async { stops.withLock { $0 += 1 } }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct PhoneSignInTests {
    @Test func theCallbackSchemeIsTheLowercasedBundleIdentifier() {
        #expect(PhoneWebSignIn.callbackScheme(bundleIdentifier: "Dev.OpenHuman.Mail.iOS") == "dev.openhuman.mail.ios")
        #expect(PhoneWebSignIn.callbackScheme(bundleIdentifier: nil) == PhoneWebSignIn.fallbackScheme)
        #expect(PhoneWebSignIn.callbackScheme(bundleIdentifier: "") == PhoneWebSignIn.fallbackScheme)
    }

    @Test func theCompletionURLUsesTheCallbackScheme() {
        let signIn = PhoneWebSignIn()
        #expect(signIn.completionURL.scheme == signIn.callbackScheme)
    }

    @Test func aPageThatIsNotGoogleSignInIsRefused() async {
        let signIn = PhoneWebSignIn()
        await #expect(throws: SystemBrowserError.unsupportedURL) {
            try await signIn.open(URL(string: "https://example.com/consent")!)
        }
    }

    @Test func cancellingTheWaitEndsItWithCancelled() async {
        let inner = InnerReceiver()
        let receiver = PhoneLoopbackReceiver(inner: inner) { _ in }
        let waiter = Task { try await receiver.waitForCallback(timeout: .seconds(60), successHTML: "") }
        receiver.cancelWait()
        await #expect(throws: OAuthError.cancelled) { _ = try await waiter.value }
    }

    @Test func stoppingStopsTheInnerReceiverAndTellsTheOwnerOnce() async {
        let inner = InnerReceiver()
        let stopped = Mutex<[UUID]>([])
        let receiver = PhoneLoopbackReceiver(inner: inner) { id in stopped.withLock { $0.append(id) } }
        await receiver.stop()
        #expect(inner.stops.withLock { $0 } == 1)
        #expect(stopped.withLock { $0 } == [receiver.id])
    }
}
