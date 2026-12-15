import CoreSpotlight
import Foundation
import MailFeatures
import Synchronization
import SwiftUI
import Testing
@testable import OpenHumanMail

@MainActor
private final class FakeScheduler: BackgroundTaskScheduling {
    var registered: [String] = []
    var launches: [String: @MainActor (BackgroundJob) -> Void] = [:]
    var submitted: [(kind: BackgroundTaskKind, identifier: String, earliest: Date)] = []

    func register(_ identifier: String, launch: @escaping @MainActor (BackgroundJob) -> Void) {
        registered.append(identifier)
        launches[identifier] = launch
    }

    func submit(_ kind: BackgroundTaskKind, identifier: String, earliest: Date) throws {
        submitted.append((kind, identifier, earliest))
    }
}

private final class JobProbe: Sendable {
    private struct State {
        var expire: (@Sendable () -> Void)?
        var completions: [Bool] = []
    }

    private let state = Mutex(State())
    var completions: [Bool] { state.withLock { $0.completions } }

    func job() -> BackgroundJob {
        BackgroundJob(onExpire: { handler in self.state.withLock { $0.expire = handler } },
                      complete: { success in self.state.withLock { $0.completions.append(success) } })
    }

    func expire() { state.withLock { $0.expire }?() }
}

@MainActor
private final class FakeHost: BackgroundTimeHosting {
    var begun = 0
    var ended: [Int] = []
    var expiration: (@MainActor () -> Void)?

    func begin(expiration: @escaping @MainActor () -> Void) -> Int {
        begun += 1
        self.expiration = expiration
        return begun
    }

    func end(_ token: Int) { ended.append(token) }
}

@MainActor
struct SystemTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func theBadgeShowsTheCountTheSharedModelLabels() {
        #expect(AppBadge.count(for: "12") == 12)
        #expect(AppBadge.count(for: "999+") == 999)
        #expect(AppBadge.count(for: "") == 0)
        var applied: [Int] = []
        let badge = AppBadge { applied.append($0) }
        badge.setBadge("7")
        badge.setBadge("")
        #expect(applied == [7, 0])
    }

    @Test func eachBackgroundKindHasItsOwnIdentifierUnderTheBundle() {
        let ids = BackgroundTaskKind.allCases.map { $0.identifier(bundleID: "dev.openhuman.mail.ios") }
        #expect(ids == ["dev.openhuman.mail.ios.refresh", "dev.openhuman.mail.ios.processing"])
    }

    @Test func theAppDeclaresItsBackgroundTasksAndUsageStrings() throws {
        let info = Bundle.main.infoDictionary ?? [:]
        let bundleID = try #require(Bundle.main.bundleIdentifier)
        let permitted = info["BGTaskSchedulerPermittedIdentifiers"] as? [String] ?? []
        for kind in BackgroundTaskKind.allCases { #expect(permitted.contains(kind.identifier(bundleID: bundleID))) }
        let modes = info["UIBackgroundModes"] as? [String] ?? []
        #expect(modes.contains("fetch") && modes.contains("processing"))
        for key in ["NSCameraUsageDescription", "NSPhotoLibraryUsageDescription", "NSContactsUsageDescription"] {
            #expect((info[key] as? String)?.isEmpty == false, "\(key)")
        }
        let types = info["CFBundleURLTypes"] as? [[String: Any]] ?? []
        let schemes = Set(types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] })
        #expect(schemes.isSuperset(of: ["openhuman", "mailto"]))
    }

    @Test func registeringAsksForEveryKindAndSchedulingSubmitsEach() {
        let scheduler = FakeScheduler()
        let refresh = BackgroundRefresh(scheduler: scheduler, bundleID: "app", work: { _ in }, now: { start })
        refresh.register()
        #expect(scheduler.registered == ["app.refresh", "app.processing"])
        refresh.schedule()
        #expect(scheduler.submitted.map(\.identifier) == ["app.refresh", "app.processing"])
        #expect(scheduler.submitted.map(\.earliest) == [start.addingTimeInterval(900), start.addingTimeInterval(3_600)])
    }

    @Test func aGrantedRunWorksUntilItsBudgetThenCompletesAndSchedulesTheNextOne() async throws {
        let scheduler = FakeScheduler()
        var deadlines: [Date] = []
        let refresh = BackgroundRefresh(scheduler: scheduler, bundleID: "app", work: { deadlines.append($0) }, now: { start })
        refresh.register()
        let probe = JobProbe()
        let launch = try #require(scheduler.launches["app.refresh"])
        launch(probe.job())
        // The launch handler runs the work on a task; wait for the job to finish through its completion
        while probe.completions.isEmpty { await Task.yield() }
        #expect(deadlines == [start.addingTimeInterval(BackgroundTaskKind.refresh.budget)])
        #expect(probe.completions == [true])
        #expect(scheduler.submitted.map(\.identifier) == ["app.refresh"], "the next run is requested when this one starts")
    }

    @Test func anExpiredRunIsCancelledAndReportedIncomplete() async {
        let scheduler = FakeScheduler()
        let refresh = BackgroundRefresh(scheduler: scheduler, bundleID: "app", work: { _ in
            try? await Task.sleep(for: .seconds(3_600))
        }, now: { start })
        let probe = JobProbe()
        let task = refresh.launch(.processing, probe.job())
        probe.expire()
        await task.value
        #expect(probe.completions == [false])
    }

    @Test func theProcessLeavesTheBackgroundTaskOnceOnReturningToTheApp() async {
        let host = FakeHost()
        let grace = BackgroundGrace(host: host, wait: { _ in })
        grace.scenePhaseChanged(.inactive)
        #expect(host.begun == 0)
        grace.scenePhaseChanged(.background)
        grace.scenePhaseChanged(.background)
        #expect(host.begun == 1 && grace.isHolding)
        grace.scenePhaseChanged(.active)
        grace.scenePhaseChanged(.active)
        #expect(host.ended == [1] && !grace.isHolding)
    }

    @Test func theHoldEndsAfterTheFlushWindowAndWhenTheSystemRunsOut() async {
        let host = FakeHost()
        let grace = BackgroundGrace(host: host, wait: { _ in })
        grace.scenePhaseChanged(.background)
        await grace.release?.value
        #expect(host.ended == [1])
        grace.scenePhaseChanged(.background)
        host.expiration?()
        #expect(host.ended == [1, 2])
    }

    @Test func onlyMailLinksAndMailtoAddressesAreMailsToOpen() throws {
        #expect(PhoneDeepLinks.handles(try #require(URL(string: "openhuman://search?q=x"))))
        #expect(PhoneDeepLinks.handles(try #require(URL(string: "MAILTO:a@b.example"))))
        #expect(!PhoneDeepLinks.handles(try #require(URL(string: "https://example.com"))))
    }

    @Test func aLinkBeforeTheMailboxIsReadyWaitsInTheQueue() throws {
        let links = DeepLinkRouter(router: { nil })
        let url = try #require(URL(string: "mailto:ada@example.com?subject=Hi"))
        #expect(PhoneDeepLinks.follow(url, with: links) == .queued)
        #expect(links.queuedCount == 1)
    }

    @Test func aSpotlightTapCarriesTheItemIdentifier() {
        let info: [AnyHashable: Any] = [CSSearchableItemActivityIdentifier: "oh.thread.1.abc"]
        #expect(PhoneDeepLinks.spotlightIdentifier(from: info) == "oh.thread.1.abc")
        #expect(PhoneDeepLinks.spotlightIdentifier(from: nil) == nil)
    }
}
