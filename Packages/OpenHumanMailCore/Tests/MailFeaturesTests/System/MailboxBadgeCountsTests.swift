import Foundation
import MailFakes
import MailModel
import OpenHumanCore
import Synchronization
import Testing
@testable import MailFeatures

final class CountFeedSource: MailDataSource {
    private struct State {
        var accounts: [AccountID]?
        var accountStreams: [AsyncThrowingStream<[Account], Error>.Continuation] = []
        var countStreams: [AccountID: [AsyncThrowingStream<MailboxCountsInfo, Error>.Continuation]] = [:]
        var latest: [AccountID: MailboxCountsInfo] = [:]
        var parting: [AccountID: [Int: MailboxCountsInfo]] = [:]
        var partingDeliveries = 0
        var accountsCalls = 0
        var liveAccounts = 0
        var countsCalls: [AccountID: Int] = [:]
        var liveCounts: [AccountID: Int] = [:]
        var countDeliveries = 0
        var threadWindowCalls = 0
    }

    private let state = Mutex(State())

    init(accounts: [AccountID]? = nil) {
        state.withLock { $0.accounts = accounts }
    }

    static func accountValues(_ ids: [AccountID]) -> [Account] {
        ids.map { Account(id: $0, email: "account\($0.rawValue)@example.test", displayName: nil, alias: nil, health: .active) }
    }

    func accounts() -> AsyncThrowingStream<[Account], Error> {
        let (stream, continuation) = AsyncThrowingStream<[Account], Error>.makeStream()
        continuation.onTermination = { [weak self] _ in self?.state.withLock { $0.liveAccounts -= 1 } }
        let current = state.withLock { state -> [AccountID]? in
            state.accountsCalls += 1
            state.liveAccounts += 1
            state.accountStreams.append(continuation)
            return state.accounts
        }
        if let current { continuation.yield(Self.accountValues(current)) }
        return stream
    }

    func counts(_ account: AccountID) -> AsyncThrowingStream<MailboxCountsInfo, Error> {
        let (stream, continuation) = AsyncThrowingStream<MailboxCountsInfo, Error>.makeStream()
        let (current, index) = state.withLock { state -> (MailboxCountsInfo?, Int) in
            state.countsCalls[account, default: 0] += 1
            state.liveCounts[account, default: 0] += 1
            let index = state.countStreams[account, default: []].count
            state.countStreams[account, default: []].append(continuation)
            return (state.latest[account], index)
        }
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            let parting = self.state.withLock { state -> MailboxCountsInfo? in
                state.liveCounts[account, default: 0] -= 1
                return state.parting[account]?.removeValue(forKey: index)
            }
            if let parting, case .enqueued(_) = continuation.yield(parting) {
                self.state.withLock { $0.partingDeliveries += 1 }
            }
        }
        if let current { deliver(current, to: continuation) }
        return stream
    }

    func threadWindow(_ location: MailLocation, account: AccountID, limit: Int) -> AsyncThrowingStream<ThreadListWindow, Error> {
        state.withLock { $0.threadWindowCalls += 1 }
        return AsyncThrowingStream { $0.finish() }
    }

    func threadDetail(_ key: ThreadKey) -> AsyncThrowingStream<ConversationDetail?, Error> { AsyncThrowingStream { $0.finish() } }
    func body(_ key: MessageKey) -> AsyncThrowingStream<BodyLoadState, Error> { AsyncThrowingStream { $0.finish() } }

    func publish(accounts ids: [AccountID]) {
        let streams = state.withLock { state -> [AsyncThrowingStream<[Account], Error>.Continuation] in
            state.accounts = ids
            return state.accountStreams
        }
        for stream in streams { stream.yield(Self.accountValues(ids)) }
    }

    func send(_ value: MailboxCountsInfo) {
        let streams = state.withLock { state -> [AsyncThrowingStream<MailboxCountsInfo, Error>.Continuation] in
            state.latest[value.account] = value
            return state.countStreams[value.account] ?? []
        }
        for stream in streams { deliver(value, to: stream) }
    }

    func sendLate(_ value: MailboxCountsInfo, subscription index: Int) {
        let stream = state.withLock { state -> AsyncThrowingStream<MailboxCountsInfo, Error>.Continuation? in
            guard let streams = state.countStreams[value.account], streams.indices.contains(index) else { return nil }
            return streams[index]
        }
        if let stream { deliver(value, to: stream) }
    }

    func sendAsItEnds(_ value: MailboxCountsInfo, subscription index: Int) {
        state.withLock { $0.parting[value.account, default: [:]][index] = value }
    }

    private func deliver(_ value: MailboxCountsInfo, to stream: AsyncThrowingStream<MailboxCountsInfo, Error>.Continuation) {
        if case .enqueued(_) = stream.yield(value) { state.withLock { $0.countDeliveries += 1 } }
    }

    var accountsCalls: Int { state.withLock { $0.accountsCalls } }
    var liveAccounts: Int { state.withLock { $0.liveAccounts } }
    var totalCountsCalls: Int { state.withLock { $0.countsCalls.values.reduce(0, +) } }
    var totalLiveCounts: Int { state.withLock { $0.liveCounts.values.reduce(0, +) } }
    var countDeliveries: Int { state.withLock { $0.countDeliveries } }
    var partingDeliveries: Int { state.withLock { $0.partingDeliveries } }
    var threadWindowCalls: Int { state.withLock { $0.threadWindowCalls } }
    func countsCalls(_ account: AccountID) -> Int { state.withLock { $0.countsCalls[account] ?? 0 } }
    func liveCounts(_ account: AccountID) -> Int { state.withLock { $0.liveCounts[account] ?? 0 } }
}

func badgeTally(_ account: AccountID, important: Int?, inbox: Int = 0) -> MailboxCountsInfo {
    MailboxCountsInfo(account: account, byLabel: [:], inboxUnread: inbox, splitUnread: [:], draftsCount: 0,
                      pendingReviewCount: 0, failedOperationCount: 0, importantUnread: important)
}

@MainActor
final class BadgeFocusBox {
    var accounts: Set<AccountID>?
}

@MainActor
final class BadgeCallTally {
    var value = 0
}

@MainActor
struct BadgeCountsFixture {
    let source: CountFeedSource
    let counts: MailboxBadgeCounts
    let defaults: ScopedDefaults
    let preferences: SystemPreferences
    let dock = FakeDockBadge()
    let menuItem = FakeMenuBarItem()

    init(accounts: [AccountID]? = nil, suite: String = "openhuman.test.badge-counts") {
        source = CountFeedSource(accounts: accounts)
        counts = MailboxBadgeCounts(data: source)
        defaults = ScopedDefaults(suite)
        preferences = SystemPreferences(defaults: defaults)
    }

    func dockModel(interval: Duration = .milliseconds(1),
                   accountFilter: (@MainActor () -> Set<AccountID>?)? = nil) -> DockBadgeModel {
        DockBadgeModel(counts: counts, badge: dock, preferences: preferences, interval: interval, accountFilter: accountFilter)
    }

    func menuModel(interval: Duration = .milliseconds(1),
                   accountFilter: (@MainActor () -> Set<AccountID>?)? = nil) -> MenuBarModel {
        MenuBarModel(data: source, counts: counts, item: menuItem, preferences: preferences, interval: interval,
                     accountFilter: accountFilter) { _ in }
    }
}

private let one = AccountID(1)
private let two = AccountID(2)

@MainActor
@Suite(.serialized)
struct MailboxBadgeCountsTests {
    @Test func theDockAndMenuBarShareOneAccountsStreamAndOneCountStreamPerAccount() async throws {
        let f = BadgeCountsFixture(accounts: [one, two])
        defer { f.defaults.cleanup() }
        f.source.send(badgeTally(one, important: 2))
        f.source.send(badgeTally(two, important: 3))
        let dock = f.dockModel()
        dock.start()
        await eventually { dock.label == "5" }
        #expect(f.source.accountsCalls == 1 && f.source.countsCalls(one) == 1 && f.source.countsCalls(two) == 1)
        let menu = f.menuModel()
        menu.start()
        await eventually { f.source.accountsCalls == 2 && f.source.threadWindowCalls >= 2 && menu.label == "5" }
        #expect(f.source.countsCalls(one) == 1 && f.source.countsCalls(two) == 1, "the menu bar count adds no count stream")
        #expect(f.source.accountsCalls == 2, "one accounts stream for the shared counts and one for the menu's thread feed")
        #expect(dock.countSource === menu.countSource && f.counts.observerCount == 2)
        menu.stop()
        dock.stop()
    }

    @Test func aLateSinkShowsTheLatestTotalAtOnceAndStoppingItKeepsTheFirstLive() async throws {
        let f = BadgeCountsFixture(accounts: [one])
        defer { f.defaults.cleanup() }
        f.source.send(badgeTally(one, important: 4))
        let dock = f.dockModel()
        dock.start()
        await eventually { dock.label == "4" }
        let menu = f.menuModel()
        menu.start()
        #expect(menu.label == "4" && f.menuItem.count == "4", "the second sink reads the current counts without waiting")
        #expect(f.source.countsCalls(one) == 1)
        menu.stop()
        #expect(f.menuItem.count == "" && f.counts.isRunning && f.counts.observerCount == 1)
        f.source.send(badgeTally(one, important: 6))
        await eventually { dock.label == "6" }
        #expect(f.source.countsCalls(one) == 1 && f.source.liveCounts(one) == 1)
        dock.stop()
    }

    @Test func stoppingTheLastSinkEndsAllCountWork() async throws {
        let f = BadgeCountsFixture(accounts: [one, two])
        defer { f.defaults.cleanup() }
        f.source.send(badgeTally(one, important: 1))
        f.source.send(badgeTally(two, important: 1))
        let dock = f.dockModel()
        let menu = f.menuModel()
        dock.start()
        menu.start()
        await eventually { dock.label == "2" && menu.label == "2" && f.source.liveAccounts == 2 }
        #expect(f.source.totalLiveCounts == 2)
        dock.stop()
        #expect(f.counts.isRunning && f.counts.observerCount == 1 && dock.total == 0 && menu.total == 2)
        menu.stop()
        #expect(!f.counts.isRunning && f.counts.observerCount == 0 && !f.counts.hasAccounts && f.counts.counts.isEmpty)
        await eventually { f.source.totalLiveCounts == 0 && f.source.liveAccounts == 0 }
        #expect(f.dock.label == "" && f.menuItem.count == "")
    }

    @Test func aRestartIgnoresAValueStillInFlightForTheStoppedRun() async throws {
        let f = BadgeCountsFixture(accounts: [one])
        defer { f.defaults.cleanup() }
        f.source.send(badgeTally(one, important: 1))
        let dock = f.dockModel()
        dock.start()
        await eventually { dock.label == "1" && f.source.countsCalls(one) == 1 }
        f.source.sendLate(badgeTally(one, important: 70), subscription: 0)
        dock.stop()
        dock.start()
        await eventually { f.source.countsCalls(one) == 2 && dock.label == "1" }
        f.source.send(badgeTally(one, important: 2))
        await eventually { dock.label == "2" }
        #expect(f.counts.counts[one]?.importantUnread == 2)
        #expect(!f.dock.history.contains("70"), "the stopped run's value never reaches the badge")
        #expect(f.source.liveCounts(one) == 1)
        dock.stop()
    }

    @Test func removingAndAddingBackAnAccountIgnoresTheOldSubscription() async throws {
        let f = BadgeCountsFixture(accounts: [one, two])
        defer { f.defaults.cleanup() }
        f.source.send(badgeTally(one, important: 1))
        f.source.send(badgeTally(two, important: 2))
        let dock = f.dockModel()
        dock.start()
        await eventually { dock.label == "3" && f.source.countsCalls(one) == 1 }
        f.source.sendAsItEnds(badgeTally(one, important: 50), subscription: 0)
        f.source.publish(accounts: [two])
        await eventually { f.source.partingDeliveries == 1 && f.source.liveCounts(one) == 0 && dock.label == "2" }
        #expect(f.counts.counts[one] == nil, "a removed account has no count")
        f.source.publish(accounts: [one, two])
        await eventually { f.source.countsCalls(one) == 2 && dock.label == "3" }
        f.source.send(badgeTally(one, important: 4))
        await eventually { dock.label == "6" }
        #expect(f.counts.counts[one]?.importantUnread == 4)
        #expect(!f.dock.history.contains("52") && !f.dock.history.contains("50"), "the removed subscription's value is dropped")
        #expect(f.source.liveCounts(one) == 1)
        dock.stop()
    }

    @Test func repeatedSnapshotsAndCountsAreSkippedButAFallToZeroIsPublished() async throws {
        let f = BadgeCountsFixture()
        defer { f.defaults.cleanup() }
        let seen = BadgeCallTally()
        let token = f.counts.addObserver { seen.value += 1 }
        #expect(f.counts.isRunning && !f.counts.hasAccounts)
        await eventually { f.source.accountsCalls == 1 }
        f.source.publish(accounts: [one, two])
        await eventually { seen.value == 1 && f.source.countsCalls(two) == 1 }
        #expect(f.counts.hasAccounts)
        f.source.publish(accounts: [two, one])
        f.source.publish(accounts: [one])
        await eventually { f.source.liveCounts(two) == 0 }
        #expect(seen.value == 2, "the same accounts in another order change nothing")
        let value = badgeTally(one, important: 3)
        f.source.send(value)
        f.source.send(value)
        f.source.send(badgeTally(one, important: 4))
        await eventually { f.counts.counts[one]?.importantUnread == 4 }
        #expect(seen.value == 4, "an identical count is not published again")
        f.source.send(badgeTally(one, important: 0))
        await eventually { f.counts.counts[one]?.importantUnread == 0 }
        #expect(seen.value == 5, "a fall to zero is published")
        f.counts.removeObserver(token)
        #expect(!f.counts.isRunning && f.counts.counts.isEmpty)
    }

    @Test func theDockAndMenuBarKeepTheirOwnModesOnOneFeed() async throws {
        let f = BadgeCountsFixture(accounts: [one, two])
        defer { f.defaults.cleanup() }
        f.source.send(badgeTally(one, important: 2, inbox: 10))
        f.source.send(badgeTally(two, important: nil, inbox: 5))
        f.preferences.dockBadge = .important
        f.preferences.menuBarCount = .inbox
        let dock = f.dockModel()
        let menu = f.menuModel()
        dock.start()
        menu.start()
        await eventually { dock.label == "2" && menu.label == "15" }
        #expect(dock.total == 2, "a missing important count adds nothing")
        f.preferences.menuBarCount = .off
        #expect(menu.total == 0 && dock.total == 2)
        await eventually { f.menuItem.count == "" }
        #expect(dock.label == "2")
        f.source.send(badgeTally(one, important: 1200, inbox: 10))
        await eventually { dock.label == "999+" }
        #expect(f.source.totalCountsCalls == 2)
        menu.stop()
        dock.stop()
    }

    @Test func focusNarrowsEachSinkAndEachKeepsItsOwnThrottle() async throws {
        let f = BadgeCountsFixture(accounts: [one, two])
        defer { f.defaults.cleanup() }
        f.source.send(badgeTally(one, important: 1))
        f.source.send(badgeTally(two, important: 10))
        let focus = BadgeFocusBox()
        let dock = f.dockModel(interval: .seconds(30), accountFilter: { focus.accounts })
        let menu = f.menuModel(accountFilter: { focus.accounts })
        dock.start()
        menu.start()
        await eventually { menu.label == "11" && dock.total == 11 }
        let dockWrites = f.dock.history.count
        focus.accounts = [one]
        #expect(dock.total == 1 && menu.total == 1, "Focus counts only the chosen accounts")
        dock.refresh()
        menu.refresh()
        await eventually { menu.label == "1" }
        for n in 2...20 { f.source.send(badgeTally(one, important: n)) }
        await eventually { menu.label == "20" && dock.total == 20 }
        #expect(f.dock.history.count == dockWrites, "the Dock waits out its own interval")
        menu.stop()
        dock.stop()
    }

    @Test func aBurstAcrossTenAccountsReachesBothBadgesThroughOneSubscriptionEach() async throws {
        let ids = (1...10).map { AccountID(Int64($0)) }
        let ticks = 100
        let expected = DockBadgeModel.text(for: ids.count * (ticks / 4))

        @MainActor func run(shared: Bool) async -> (subscriptions: Int, deliveries: Int, dock: String, menu: String) {
            let f = BadgeCountsFixture(accounts: ids, suite: "openhuman.test.badge-counts.burst")
            defer { f.defaults.cleanup() }
            let dock: DockBadgeModel
            let menu: MenuBarModel
            if shared {
                dock = f.dockModel()
                menu = f.menuModel()
            } else {
                dock = DockBadgeModel(data: f.source, badge: f.dock, preferences: f.preferences, interval: .milliseconds(1))
                menu = MenuBarModel(data: f.source, item: f.menuItem, preferences: f.preferences, interval: .milliseconds(1)) { _ in }
            }
            dock.start()
            menu.start()
            let streams = shared ? ids.count : ids.count * 2
            await eventually { f.source.totalCountsCalls == streams }
            for tick in 1...ticks {
                for id in ids { f.source.send(badgeTally(id, important: tick / 4)) }
            }
            await eventually { dock.label == expected && menu.label == expected }
            let result = (f.source.totalCountsCalls, f.source.countDeliveries, f.dock.label, f.menuItem.count)
            menu.stop()
            dock.stop()
            return result
        }

        let separate = await run(shared: false)
        let shared = await run(shared: true)
        #expect(separate.subscriptions == ids.count * 2 && separate.deliveries == ids.count * ticks * 2)
        #expect(shared.subscriptions == ids.count, "one count stream per account")
        #expect(shared.deliveries == ids.count * ticks, "each tick is delivered once")
        #expect(shared.subscriptions * 2 <= separate.subscriptions && shared.deliveries * 2 <= separate.deliveries)
        #expect(shared.dock == expected && shared.menu == expected && separate.dock == expected && separate.menu == expected)
    }
}
