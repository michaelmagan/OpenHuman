import Foundation
import GRDB
import OpenHumanCore
import OpenHumanStoreTesting
import Synchronization
import Testing
@testable import OpenHumanStore

/// A test clock that reports each sleep, so a test advances time only once the refresh is waiting.
final class SleepReportingClock: OHClock {
    let base = TestClock()
    let sleeps: AsyncStream<Date>
    private let report: AsyncStream<Date>.Continuation
    private let count = Mutex(0)

    init() { (sleeps, report) = AsyncStream.makeStream(of: Date.self) }

    var now: Date { base.now }
    var sleepCount: Int { count.withLock { $0 } }

    func sleep(until deadline: Date) async throws {
        count.withLock { $0 += 1 }
        report.yield(deadline)
        try await base.sleep(until: deadline)
    }

    func advance(by duration: Duration) { base.advance(by: duration) }
}

/// An observation whose change feed and reads the test drives by hand.
final class HandDrivenObservation: Sendable {
    typealias Event = StoreObservation<Int>.Event
    private struct State {
        var value = 0
        var reads = 0
    }
    private let state = Mutex(State())
    private let feed: AsyncThrowingStream<Event, Error>
    private let input: AsyncThrowingStream<Event, Error>.Continuation
    let ended: AsyncStream<Void>
    private let end: AsyncStream<Void>.Continuation
    let readValues: AsyncStream<Int>
    private let readReport: AsyncStream<Int>.Continuation

    init() {
        (feed, input) = AsyncThrowingStream.makeStream(of: Event.self)
        (ended, end) = AsyncStream.makeStream(of: Void.self)
        (readValues, readReport) = AsyncStream.makeStream(of: Int.self)
        let end = self.end
        input.onTermination = { _ in end.yield() }
    }

    var reads: Int { state.withLock { $0.reads } }

    var observation: StoreObservation<Int> {
        let feed = self.feed
        return StoreObservation(values: { AsyncThrowingStream { $0.finish() } },
                                current: { [self] in
                                    let value = state.withLock { s in
                                        s.reads += 1
                                        return s.value
                                    }
                                    readReport.yield(value)
                                    return value
                                },
                                changes: { feed })
    }

    func start() { input.yield(.value(state.withLock { $0.value })) }

    func commit(_ value: Int) {
        state.withLock { $0.value = value }
        input.yield(.changed)
    }

    func fail(_ error: any Error) { input.finish(throwing: error) }
}

@Suite struct ThrottledObservationTests {
    static let interval: Duration = .milliseconds(250)

    @Test func theFirstValueArrivesAtOnceAndABurstIsReadOnceWhenTheIntervalEnds() async throws {
        let source = HandDrivenObservation()
        let clock = SleepReportingClock()
        var sleeps = clock.sleeps.makeAsyncIterator()
        var values = source.observation.throttledValues(every: Self.interval, clock: clock).makeAsyncIterator()
        source.start()
        #expect(try await values.next() == 0)
        #expect(source.reads == 0, "the first value comes from the feed, with no second read")

        for n in 1...10 { source.commit(n) }
        let deadline = try #require(await sleeps.next())
        #expect(deadline == clock.base.now.addingTimeInterval(Self.interval.timeInterval))
        clock.advance(by: Self.interval)
        #expect(try await values.next() == 10, "the read after the interval sees the last commit")
        #expect(source.reads == 1, "ten commits inside one interval cost one read")
    }

    @Test func aChangeAfterAQuietIntervalIsReadAtOnce() async throws {
        let source = HandDrivenObservation()
        let clock = SleepReportingClock()
        var values = source.observation.throttledValues(every: Self.interval, clock: clock).makeAsyncIterator()
        source.start()
        #expect(try await values.next() == 0)
        clock.advance(by: Self.interval)
        source.commit(1)
        #expect(try await values.next() == 1)
        #expect(source.reads == 1)
        #expect(clock.sleepCount == 0)
    }

    @Test func aChangeThatLeavesTheValueAloneIsNotDelivered() async throws {
        let source = HandDrivenObservation()
        let clock = SleepReportingClock()
        var sleeps = clock.sleeps.makeAsyncIterator()
        var reads = source.readValues.makeAsyncIterator()
        var values = source.observation.throttledValues(every: Self.interval, clock: clock).makeAsyncIterator()
        source.start()
        #expect(try await values.next() == 0)
        clock.advance(by: Self.interval)
        source.commit(0)
        #expect(await reads.next() == 0)
        source.commit(2)
        _ = await sleeps.next()
        clock.advance(by: Self.interval)
        #expect(try await values.next() == 2, "the unchanged read was not delivered")
        #expect(source.reads == 2)
    }

    @Test func cancellingEndsTheFeedAndAPendingWait() async throws {
        let source = HandDrivenObservation()
        let clock = SleepReportingClock()
        var sleeps = clock.sleeps.makeAsyncIterator()
        var ended = source.ended.makeAsyncIterator()
        let stream = source.observation.throttledValues(every: Self.interval, clock: clock)
        let (first, delivered) = AsyncStream.makeStream(of: Int.self)
        let consumer = Task {
            for try await value in stream { delivered.yield(value) }
        }
        source.start()
        var firsts = first.makeAsyncIterator()
        #expect(await firsts.next() == 0)
        source.commit(1)
        _ = await sleeps.next()

        consumer.cancel()
        _ = await ended.next()
        #expect(clock.base.sleeperCount == 0, "the refresh stopped waiting")
        clock.advance(by: Self.interval)
        #expect(source.reads == 0)
    }

    @Test func aFeedFailureEndsTheStreamWithTheError() async throws {
        let source = HandDrivenObservation()
        var values = source.observation.throttledValues(every: Self.interval, clock: SleepReportingClock()).makeAsyncIterator()
        source.start()
        #expect(try await values.next() == 0)
        source.fail(StoreError.busy)
        do {
            _ = try await values.next()
            Issue.record("the stream ended without the feed's error")
        } catch {
            #expect(error is StoreError)
        }
    }

    @Test func anObservationWithoutAFeedKeepsItsOwnValues() async throws {
        let observation = StoreObservation<Int>(values: {
            AsyncThrowingStream { continuation in
                continuation.yield(1)
                continuation.yield(2)
                continuation.finish()
            }
        })
        var seen: [Int] = []
        for try await value in observation.throttledValues(every: Self.interval, clock: SleepReportingClock()) {
            seen.append(value)
        }
        #expect(seen == [1, 2])
    }
}

/// Counts reads of a store observation's fetch.
private final class ReadCounter: Sendable {
    private let count = Mutex(0)
    var reads: Int { count.withLock { $0 } }
    func read() { count.withLock { $0 += 1 } }
}

@Suite struct StoreThrottledObservationTests {
    static let interval: Duration = .milliseconds(250)

    @Test func aStoreObservationReadsOnceForABurstOfCommitsAndEndsAtTheLastOne() async throws {
        let (store, account) = try OpenHumanStoreTesting.storeWithAccount()
        let counter = ReadCounter()
        let observation = store.observe { db in
            counter.read()
            return try Int.fetchOne(db, sql: "SELECT count(*) FROM messages") ?? 0
        }
        let clock = SleepReportingClock()
        var sleeps = clock.sleeps.makeAsyncIterator()
        var values = observation.throttledValues(every: Self.interval, clock: clock).makeAsyncIterator()
        #expect(try await values.next() == 0)
        #expect(counter.reads == 1)

        for n in 1...10 {
            _ = try store.upsertMessages([.fixture("burst\(n)", minutes: n)], account: account, generation: 1)
        }
        _ = await sleeps.next()
        clock.advance(by: Self.interval)
        #expect(try await values.next() == 10)
        #expect(counter.reads == 2, "ten commits inside one interval cost one read")
    }

    @Test func aThrottledSearchDeliversItsFirstPageAtOnceAndTheFinalPageAfterABurst() async throws {
        let f = try SearchFixture()
        let id = f.store.writerID
        let clock = SleepReportingClock()
        var sleeps = clock.sleeps.makeAsyncIterator()
        let observation = f.store.observeSearch(try parseSearchQuery("sushi"), accounts: nil, limit: 50)
        let consumer = Collector(StoreObservation(values: {
            observation.throttledValues(every: Self.interval, clock: clock)
        }))
        try #require(await consumer.waitForCount(1))
        #expect(consumer.values.first?.hits.count == 1)
        #expect(ObservationRegistry.active(id) == 1)

        for n in 1...10 {
            _ = try f.store.upsertMessages([.fixture("sushi-\(n)", minutes: 600 + n, subject: "Sushi \(n)", snippet: "x")],
                                           account: f.account, generation: 1)
        }
        _ = await sleeps.next()
        clock.advance(by: Self.interval)
        try #require(await consumer.waitForCount(2))
        #expect(consumer.values.last?.hits.count == 11)

        consumer.stop()
        #expect(await waitUntil { ObservationRegistry.active(id) == 0 })
    }
}
