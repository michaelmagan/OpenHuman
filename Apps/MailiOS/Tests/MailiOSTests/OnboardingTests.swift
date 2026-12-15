import Foundation
import MailFeatures
import Testing
@testable import OpenHumanMail

@MainActor
private final class FakePermissions: PhonePermissionsPort {
    var states: [PhonePermission: PhonePermissionState]
    var requested: [PhonePermission] = []
    var settingsOpened = 0
    var grantOnRequest = true

    init(_ states: [PhonePermission: PhonePermissionState] = [:]) { self.states = states }

    func state(_ permission: PhonePermission) async -> PhonePermissionState { states[permission] ?? .notAsked }

    func request(_ permission: PhonePermission) async -> PhonePermissionState {
        requested.append(permission)
        states[permission] = grantOnRequest ? .granted : .denied
        return states[permission] ?? .denied
    }

    func openSettings() { settingsOpened += 1 }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct OnboardingTests {
    @Test func stepsAdvanceInOrderAndFinishingMarksItDone() {
        let store = InMemoryPhoneOnboardingStore()
        let flow = OnboardingFlow(store: store)
        #expect(flow.step == .welcome && flow.isFirst && !flow.canGoBack)
        var seen = [flow.step]
        while !flow.isLast { flow.next(); seen.append(flow.step) }
        #expect(seen == TourStep.allCases)
        #expect(!store.load().completed)
        flow.next()
        #expect(flow.isFinished && store.load().completed)
    }

    @Test func backStopsAtTheFirstStepAndGoToIgnoresBadIndexes() {
        let flow = OnboardingFlow(store: InMemoryPhoneOnboardingStore())
        flow.back()
        #expect(flow.index == 0)
        flow.go(to: 3)
        #expect(flow.step == .select)
        flow.go(to: 99)
        flow.go(to: -1)
        #expect(flow.index == 3)
        flow.back()
        #expect(flow.step == .hold)
    }

    @Test func skippingCompletesFromAnyStep() {
        let store = InMemoryPhoneOnboardingStore()
        let flow = OnboardingFlow(store: store)
        flow.next()
        flow.skip()
        #expect(flow.isFinished && store.load().completed)
    }

    @Test func firstRunOpensOnceOnLiveAccountsOnly() {
        let store = InMemoryPhoneOnboardingStore()
        #expect(OnboardingFlow.shouldPresentOnFirstRun(store: store, isFake: false))
        #expect(!OnboardingFlow.shouldPresentOnFirstRun(store: store, isFake: true))
        OnboardingFlow(store: store).skip()
        #expect(!OnboardingFlow.shouldPresentOnFirstRun(store: store, isFake: false))
    }

    @Test func replayStillWorksAfterCompletion() {
        let store = InMemoryPhoneOnboardingStore(PhoneOnboardingState(completed: true))
        let flow = OnboardingFlow(store: store)
        #expect(flow.step == .welcome && !flow.isFinished)
    }

    @Test func storePersistsThroughUserDefaults() throws {
        let suite = "OnboardingTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UserDefaultsPhoneOnboardingStore(defaults: defaults)
        #expect(!store.load().completed)
        store.save(PhoneOnboardingState(completed: true))
        #expect(UserDefaultsPhoneOnboardingStore(defaults: defaults).load().completed)
    }

    @Test func permissionRowsReflectStateAndNeverBlock() async {
        let port = FakePermissions([.notifications: .granted, .contacts: .denied])
        let model = PhonePermissionsModel(port: port)
        await model.refresh()
        let rows = Dictionary(uniqueKeysWithValues: model.rows.map { ($0.permission, $0) })
        #expect(rows[.notifications]?.actionTitle == nil)
        #expect(rows[.contacts]?.actionTitle == "Open Settings")
        #expect(rows[.backgroundRefresh]?.actionTitle == "Open Settings")
        #expect(!model.blocksContinuing)
    }

    @Test func askingRequestsOnceAndDenialLeavesSettingsAsTheOnlyAction() async throws {
        let port = FakePermissions()
        port.grantOnRequest = false
        let model = PhonePermissionsModel(port: port)
        await model.refresh()
        let row = try #require(model.rows.first { $0.permission == .contacts })
        #expect(row.actionTitle == "Allow")
        await model.perform(row)
        #expect(port.requested == [.contacts] && port.settingsOpened == 0)
        let denied = try #require(model.rows.first { $0.permission == .contacts })
        #expect(denied.state == .denied && denied.actionTitle == "Open Settings")
        await model.perform(denied)
        #expect(port.requested == [.contacts] && port.settingsOpened == 1)
    }

    @Test func backgroundRefreshIsNeverRequestedOnlyOpenedInSettings() async throws {
        let port = FakePermissions()
        let model = PhonePermissionsModel(port: port)
        await model.refresh()
        let row = try #require(model.rows.first { $0.permission == .backgroundRefresh })
        await model.perform(row)
        #expect(port.requested.isEmpty && port.settingsOpened == 1)
    }

    @Test func feedbackSharesAFileNamedFromTheClock() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("feedback-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var sharedURL: URL?
        let model = SendFeedbackModel(SendFeedbackDependencies(
            runner: nil, now: { Date(timeIntervalSince1970: 0) },
            appInfo: { DiagnosticsAppInfo(version: "1.0", build: "1", gitCommit: "abcdef1", os: "Version 27.0", dataMode: "test") },
            share: { sharedURL = $0 }, temporaryRoot: root))
        model.note = "hello"
        await model.share()
        let url = try #require(sharedURL)
        #expect(url.lastPathComponent == "OpenHuman-feedback-19700101-000000.zip")
        #expect(FileManager.default.fileExists(atPath: url.path))
        model.removeSharedCopyNow()
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}
