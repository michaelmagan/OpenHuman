import Foundation
import SwiftUI
import Synchronization
import Testing
@testable import OpenHumanMail

private final class FakeAuthenticator: DeviceAuthenticating {
    private let state = Mutex((available: true, succeeds: true, reasons: [String]()))

    var available: Bool {
        get { state.withLock { $0.available } }
        set { state.withLock { $0.available = newValue } }
    }
    var succeeds: Bool {
        get { state.withLock { $0.succeeds } }
        set { state.withLock { $0.succeeds = newValue } }
    }
    var reasons: [String] { state.withLock { $0.reasons } }

    func canAuthenticate() -> Bool { available }

    func authenticate(reason: String) async -> Bool {
        state.withLock {
            $0.reasons.append(reason)
            return $0.succeeds
        }
    }
}

private final class TestClock {
    var now = Date(timeIntervalSince1970: 1_000_000)
    func advance(_ seconds: TimeInterval) { now.addTimeInterval(seconds) }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct AppLockTests {
    private func defaults() -> UserDefaults {
        let name = "AppLockTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func model(enabled: Bool = false, delay: AppLockDelay = .fiveMinutes, defaults: UserDefaults? = nil,
                       authenticator: FakeAuthenticator = FakeAuthenticator(), clock: TestClock = TestClock()) -> AppLockModel {
        let store = defaults ?? self.defaults()
        store.set(enabled, forKey: AppLockModel.enabledKey)
        store.set(delay.rawValue, forKey: AppLockModel.delayKey)
        return AppLockModel(defaults: store, authenticator: authenticator, now: { clock.now })
    }

    @Test func offByDefaultAndNeverCovers() {
        let lock = AppLockModel(defaults: defaults(), authenticator: FakeAuthenticator())
        #expect(!lock.isEnabled && !lock.isLocked && !lock.isCovered)
        lock.scenePhaseChanged(.background)
        lock.scenePhaseChanged(.active)
        #expect(!lock.isLocked)
    }

    @Test func startsLockedWhenEnabled() {
        let lock = model(enabled: true)
        #expect(lock.isLocked && lock.isCovered)
    }

    @Test func returningWithinTheDelayStaysUnlocked() async {
        let clock = TestClock()
        let lock = model(enabled: true, clock: clock)
        await lock.unlock()
        lock.scenePhaseChanged(.background)
        clock.advance(299)
        lock.scenePhaseChanged(.active)
        #expect(!lock.isLocked && !lock.isCovered)
    }

    @Test func returningAfterTheDelayLocks() async {
        let clock = TestClock()
        let lock = model(enabled: true, clock: clock)
        await lock.unlock()
        lock.scenePhaseChanged(.background)
        clock.advance(300)
        lock.scenePhaseChanged(.active)
        #expect(lock.isLocked && lock.isCovered)
    }

    @Test func immediatelyLocksOnEveryReturn() async {
        let lock = model(enabled: true, delay: .immediately)
        await lock.unlock()
        lock.scenePhaseChanged(.background)
        lock.scenePhaseChanged(.active)
        #expect(lock.isLocked)
    }

    @Test func inactiveAloneDoesNotStartTheClockButShieldsTheMail() async {
        let clock = TestClock()
        let lock = model(enabled: true, delay: .immediately, clock: clock)
        await lock.unlock()
        lock.scenePhaseChanged(.inactive)
        #expect(lock.isCovered && !lock.isLocked)
        lock.scenePhaseChanged(.active)
        #expect(!lock.isCovered)
    }

    @Test func backgroundTimeIsMeasuredFromTheFirstBackgroundEvent() async {
        let clock = TestClock()
        let lock = model(enabled: true, delay: .oneMinute, clock: clock)
        await lock.unlock()
        lock.scenePhaseChanged(.background)
        clock.advance(40)
        lock.scenePhaseChanged(.background)
        clock.advance(40)
        lock.scenePhaseChanged(.active)
        #expect(lock.isLocked)
    }

    @Test func failedAuthenticationKeepsTheLock() async {
        let authenticator = FakeAuthenticator()
        authenticator.succeeds = false
        let lock = model(enabled: true, authenticator: authenticator)
        await lock.unlock()
        #expect(lock.isLocked && !lock.isAuthenticating)
        authenticator.succeeds = true
        await lock.unlock()
        #expect(!lock.isLocked)
    }

    @Test func enablingAuthenticatesStoresAndStaysUnlocked() async {
        let store = defaults()
        let authenticator = FakeAuthenticator()
        let lock = model(defaults: store, authenticator: authenticator)
        await lock.setEnabled(true)
        #expect(lock.isEnabled && !lock.isLocked)
        #expect(store.bool(forKey: AppLockModel.enabledKey))
        #expect(authenticator.reasons.count == 1)
    }

    @Test func enablingWithoutAPasscodeExplainsAndChangesNothing() async {
        let authenticator = FakeAuthenticator()
        authenticator.available = false
        let lock = model(authenticator: authenticator)
        await lock.setEnabled(true)
        #expect(!lock.isEnabled && lock.message != nil)
        #expect(authenticator.reasons.isEmpty)
    }

    @Test func disablingNeedsAuthentication() async {
        let authenticator = FakeAuthenticator()
        let lock = model(enabled: true, authenticator: authenticator)
        authenticator.succeeds = false
        await lock.setEnabled(false)
        #expect(lock.isEnabled && lock.message != nil)
        authenticator.succeeds = true
        await lock.setEnabled(false)
        #expect(!lock.isEnabled && !lock.isLocked && !lock.isCovered)
    }

    @Test func delayIsStoredAndRestored() {
        let store = defaults()
        let lock = model(defaults: store)
        lock.setDelay(.fifteenMinutes)
        #expect(AppLockModel(defaults: store, authenticator: FakeAuthenticator()).delay == .fifteenMinutes)
    }
}
