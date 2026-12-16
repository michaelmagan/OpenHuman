import Foundation
import Synchronization
import Testing

@testable import OpenHumanAI
@testable import OpenHumanAITesting

private final class CallCounter: Sendable {
    private let count = Mutex(0)
    func increment() { count.withLock { $0 += 1 } }
    var value: Int { count.withLock { $0 } }
}

/// A local classifier that pauses each call on a latch and ignores cancellation, like a native model mid-run.
private struct LatchedClassifier: AIClassificationProvider {
    let id: AIProviderID = "local.embeddings"
    let displayName = "Latched classifier"
    let dataLocation: AIDataLocation = .onDevice
    let latch: TestLatch
    let calls: CallCounter

    func availability() async -> AIAvailability { .available }
    func modelVersion() async -> String? { "latched-1" }
    func classify(_ input: ClassificationInput) async throws -> TriageResult {
        calls.increment()
        await latch.pause()
        return TriageResult(category: .newsletter, priority: 0, reason: "Weekly digest.")
    }
    func autoLabel(_ input: ClassificationInput) async throws -> AutoLabelCategory? { nil }
}

private func isJoined<Value>(_ event: AISingleFlight<Value>.Event) -> Bool {
    if case .joined = event { return true }
    return false
}

private func isLeft<Value>(_ event: AISingleFlight<Value>.Event) -> Bool {
    if case .left = event { return true }
    return false
}

@Suite struct SingleFlightTests {
    @Test func concurrentIdenticalClassificationsShareOneCallAndSurviveACancelledCaller() async throws {
        let latch = TestLatch()
        let calls = CallCounter()
        let llm = ScriptedProvider(id: .appleSystem, capabilities: .fake(contextTokens: 4_096))
        let features = makeFeatures([llm], classifiers: [LatchedClassifier(latch: latch, calls: calls)],
                                    settings: AISettings(classifier: .localModel))
        let (events, sink) = AsyncStream<AISingleFlight<TriageResult>.Event>.makeStream()
        features.classifierFlights.observe { sink.yield($0) }
        var iterator = events.makeAsyncIterator()
        var entered = latch.entered.makeAsyncIterator()

        let first = Task { try await features.classify(SyntheticThreads.short()) }
        _ = await entered.next()
        let second = Task { try await features.classify(SyntheticThreads.short()) }
        await nextEvent(&iterator, matching: isJoined)

        first.cancel()
        await nextEvent(&iterator, matching: isLeft)
        #expect(await aiError { _ = try await first.value } == .cancelled)

        latch.open()
        let result = try await second.value
        #expect(result.category == .newsletter && result.providerID == "local.embeddings")
        #expect(calls.value == 1)
        #expect(features.classifierFlights.inFlight == 0)
        #expect(llm.requests.isEmpty)

        _ = try await features.classify(SyntheticThreads.short())
        #expect(calls.value == 1)
    }

    @Test func differentKeysRunSeparately() async throws {
        let flights = AISingleFlight<Int>()
        let calls = CallCounter()
        async let a = flights.run("a") { calls.increment(); return 1 }
        async let b = flights.run("b") { calls.increment(); return 2 }
        let (first, second) = try await (a, b)
        #expect(first.value == 1 && second.value == 2)
        #expect(calls.value == 2)
    }

    @Test func aJoinerReceivesTheResultAndIsMarkedJoined() async throws {
        let flights = AISingleFlight<Int>()
        let latch = TestLatch()
        let calls = CallCounter()
        let (events, sink) = AsyncStream<AISingleFlight<Int>.Event>.makeStream()
        flights.observe { sink.yield($0) }
        var iterator = events.makeAsyncIterator()
        var entered = latch.entered.makeAsyncIterator()

        let leader = Task { try await flights.run("k") { calls.increment(); await latch.pause(); return 42 } }
        _ = await entered.next()
        let joiner = Task { try await flights.run("k") { calls.increment(); return -1 } }
        await nextEvent(&iterator, matching: isJoined)
        latch.open()

        let led = try await leader.value
        let joined = try await joiner.value
        #expect(led.value == 42 && !led.joined)
        #expect(joined.value == 42 && joined.joined)
        #expect(calls.value == 1)
        #expect(flights.inFlight == 0)
    }

    @Test func theSharedTaskIsCancelledOnlyWhenEveryCallerLeaves() async throws {
        let flights = AISingleFlight<Bool>()
        let latch = TestLatch()
        let calls = CallCounter()
        let (events, sink) = AsyncStream<AISingleFlight<Bool>.Event>.makeStream()
        flights.observe { sink.yield($0) }
        var iterator = events.makeAsyncIterator()
        var entered = latch.entered.makeAsyncIterator()
        let sawCancellation = LockedBox<Bool?>(nil)

        let only = Task {
            try await flights.run("k") {
                calls.increment()
                await latch.pause()
                sawCancellation.withLock { $0 = Task.isCancelled }
                return true
            }
        }
        _ = await entered.next()
        only.cancel()
        await nextEvent(&iterator) { $0 == .abandoned("k") }
        #expect(await aiError { _ = try await only.value } == .cancelled)
        #expect(flights.inFlight == 0)

        latch.open()
        await nextEvent(&iterator) { $0 == .finished("k") }
        #expect(sawCancellation.withLock { $0 } == true)

        let fresh = try await flights.run("k") { calls.increment(); return false }
        #expect(fresh.value == false && !fresh.joined)
        #expect(calls.value == 2)
    }

    @Test func aFailureReachesEveryCallerAndIsNotRemembered() async throws {
        let flights = AISingleFlight<Int>()
        let latch = TestLatch()
        let (events, sink) = AsyncStream<AISingleFlight<Int>.Event>.makeStream()
        flights.observe { sink.yield($0) }
        var iterator = events.makeAsyncIterator()
        var entered = latch.entered.makeAsyncIterator()

        let leader = Task {
            try await flights.run("k") { () async throws -> Int in
                await latch.pause()
                throw AIError.providerFailed("boom")
            }
        }
        _ = await entered.next()
        let joiner = Task { try await flights.run("k") { 7 } }
        await nextEvent(&iterator, matching: isJoined)
        latch.open()

        #expect(await aiError { _ = try await leader.value } == .providerFailed("boom"))
        #expect(await aiError { _ = try await joiner.value } == .providerFailed("boom"))
        #expect(try await flights.run("k") { 7 }.value == 7)
    }
}
