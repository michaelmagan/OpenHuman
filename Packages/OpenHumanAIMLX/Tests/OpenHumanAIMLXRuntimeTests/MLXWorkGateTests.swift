import Foundation
import OpenHumanAI
import Synchronization
import Testing

@testable import OpenHumanAIMLXRuntime

/// Opens once. Waiters resume when it opens, or at once if it is already open. Task cancellation does not
/// resume a waiter.
final class Latch: Sendable {
    private let state = Mutex<(open: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

    func open() {
        let waiters = state.withLock { state in
            state.open = true
            let waiters = state.waiters
            state.waiters = []
            return waiters
        }
        for waiter in waiters { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = state.withLock { state in
                if state.open { return true }
                state.waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }
}

/// Records what ran, in order, and the most operations that were inside the permit at once.
final class Journal: Sendable {
    private let state = Mutex<(entries: [String], active: Int, peak: Int)>(([], 0, 0))

    var entries: [String] { state.withLock { $0.entries } }
    var peak: Int { state.withLock { $0.peak } }

    func note(_ entry: String) { state.withLock { $0.entries.append(entry) } }

    func enter(_ name: String) {
        state.withLock { state in
            state.entries.append(name)
            state.active += 1
            state.peak = max(state.peak, state.active)
        }
    }

    func leave() { state.withLock { $0.active -= 1 } }
}

struct GateProbe {
    let gate: MLXWorkGate
    let events: AsyncStream<MLXWorkGate.Event>

    init() {
        let (events, sink) = AsyncStream<MLXWorkGate.Event>.makeStream()
        self.events = events
        gate = MLXWorkGate(observer: { sink.yield($0) })
    }
}

struct ExpectedFailure: Error {}

/// A stand-in for a native generation worker. It yields `events`, optionally finishes its stream, optionally
/// runs until cancelled, then holds its cleanup until `cleanup` opens.
struct FakeWorker: Sendable {
    let journal: Journal
    let started = Latch()
    let cleanupStarted = Latch()
    let cleanup = Latch()

    func start(_ events: [MLXWorkerEvent], finishFirst: Bool = false, runUntilCancelled: Bool = false)
        -> (AsyncStream<MLXWorkerEvent>, Task<Void, Never>)
    {
        let (stream, sink) = AsyncStream<MLXWorkerEvent>.makeStream()
        let journal = self.journal
        let started = self.started
        let cleanupStarted = self.cleanupStarted
        let cleanup = self.cleanup
        let task = Task {
            journal.note("worker started")
            started.open()
            for event in events { sink.yield(event) }
            if finishFirst { sink.finish() }
            if runUntilCancelled {
                let cancelled = Latch()
                await withTaskCancellationHandler {
                    await cancelled.wait()
                } onCancel: {
                    cancelled.open()
                }
                journal.note("worker cancelled")
            }
            cleanupStarted.open()
            await cleanup.wait()
            journal.note("worker cleanup done")
            sink.finish()
        }
        return (stream, task)
    }
}

func generation(_ probe: GateProbe, slot: MLXSessionSlot<String>, hint: AISchedulingHint = .interactive,
                _ start: @escaping @Sendable () -> (AsyncStream<MLXWorkerEvent>, Task<Void, Never>))
    -> AsyncThrowingStream<String, Error>
{
    MLXGeneration.stream(gate: probe.gate, hint: hint, slot: slot, start: { _ in start() }, classify: { $0 })
}

/// Reads the whole stream and returns the chunks with the error that ended it, if any.
func drainAll(_ stream: AsyncThrowingStream<String, Error>) async -> (chunks: [String], error: (any Error)?) {
    var chunks: [String] = []
    do {
        for try await chunk in stream { chunks.append(chunk) }
        return (chunks, nil)
    } catch {
        return (chunks, error)
    }
}

@Suite(.timeLimit(.minutes(1))) struct MLXWorkGateTests {
    @Test func interactiveWaitersGoFirstAndEachQueueKeepsItsOrder() async throws {
        let probe = GateProbe()
        var events = probe.events.makeAsyncIterator()
        let journal = Journal()
        let hold = Latch()
        let owner = Task {
            try await probe.gate.withPermit(.background) {
                journal.enter("owner")
                await hold.wait()
                journal.leave()
            }
        }
        #expect(await events.next() == .granted(.background))
        var waiters: [Task<Void, any Error>] = []
        let order: [(String, AISchedulingHint)] = [
            ("B1", .background), ("B2", .background), ("F1", .interactive), ("F2", .interactive),
        ]
        for (name, hint) in order {
            waiters.append(Task {
                try await probe.gate.withPermit(hint) {
                    journal.enter(name)
                    await Task.yield()
                    journal.leave()
                    if name == "F1" { throw ExpectedFailure() }
                }
            })
            #expect(await events.next() == .queued(hint))
        }
        hold.open()
        try await owner.value
        var failures = 0
        for waiter in waiters {
            do {
                try await waiter.value
            } catch is ExpectedFailure {
                failures += 1
            }
        }
        #expect(journal.entries == ["owner", "F1", "F2", "B1", "B2"])
        #expect(journal.peak == 1)
        #expect(failures == 1)

        try await probe.gate.withPermit(.background) { journal.note("after") }
        #expect(journal.entries.last == "after")
    }

    @Test func aWaiterCancelledBeforeAdmissionNeverRunsAndLaterWaitersStillDo() async throws {
        let probe = GateProbe()
        var events = probe.events.makeAsyncIterator()
        let journal = Journal()
        let hold = Latch()
        let owner = Task {
            try await probe.gate.withPermit(.interactive) {
                journal.enter("owner")
                await hold.wait()
                journal.leave()
            }
        }
        #expect(await events.next() == .granted(.interactive))
        let b1 = Task { try await probe.gate.withPermit(.background) { journal.enter("B1"); journal.leave() } }
        #expect(await events.next() == .queued(.background))
        let b2 = Task { try await probe.gate.withPermit(.background) { journal.enter("B2"); journal.leave() } }
        #expect(await events.next() == .queued(.background))

        b1.cancel()
        #expect(await events.next() == .cancelled(.background))
        await #expect(throws: CancellationError.self) { try await b1.value }

        let f1 = Task { try await probe.gate.withPermit(.interactive) { journal.enter("F1"); journal.leave() } }
        #expect(await events.next() == .queued(.interactive))
        f1.cancel()
        hold.open()
        await #expect(throws: CancellationError.self) { try await f1.value }
        try await owner.value
        try await b2.value
        #expect(journal.entries == ["owner", "B2"])
        #expect(journal.peak == 1)
    }

    @Test func anAlreadyCancelledTaskIsNotAdmitted() async throws {
        let probe = GateProbe()
        let journal = Journal()
        let attempt = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await probe.gate.withPermit(.interactive) { journal.note("ran") }
        }
        await #expect(throws: CancellationError.self) { try await attempt.value }
        try await probe.gate.withPermit(.background) { journal.note("next") }
        #expect(journal.entries == ["next"])
    }

    @Test func aTerminatedStreamKeepsThePermitUntilItsWorkerCleanupReturns() async throws {
        let probe = GateProbe()
        var events = probe.events.makeAsyncIterator()
        let journal = Journal()
        let worker = FakeWorker(journal: journal)
        let slot = MLXSessionSlot("model")
        let consumer = Task {
            let stream = generation(probe, slot: slot) {
                worker.start([.chunk("a"), .chunk("b")], runUntilCancelled: true)
            }
            for try await chunk in stream {
                journal.note("got " + chunk)
                break
            }
        }
        #expect(await events.next() == .granted(.interactive))
        try await consumer.value
        await worker.cleanupStarted.wait()

        let next = Task { try await probe.gate.withPermit(.interactive) { journal.note("next generation") } }
        #expect(await events.next() == .queued(.interactive))
        let unload = Task { await slot.unload(gate: probe.gate) { journal.note("cache cleared") } }
        #expect(await events.next() == .queued(.interactive))
        #expect(journal.entries == ["worker started", "got a", "worker cancelled"])

        worker.cleanup.open()
        try await next.value
        await unload.value
        #expect(journal.entries == [
            "worker started", "got a", "worker cancelled", "worker cleanup done", "next generation", "cache cleared",
        ])
        #expect(slot.borrow() == nil)
    }

    @Test func normalCompletionWaitsForTheWorkerBeforeReleasing() async throws {
        let probe = GateProbe()
        var events = probe.events.makeAsyncIterator()
        let journal = Journal()
        let worker = FakeWorker(journal: journal)
        let slot = MLXSessionSlot("model")
        let consumer = Task {
            await drainAll(generation(probe, slot: slot) { worker.start([.chunk("a"), .chunk("b")], finishFirst: true) })
        }
        #expect(await events.next() == .granted(.interactive))
        await worker.cleanupStarted.wait()
        let next = Task { try await probe.gate.withPermit(.background) { journal.note("next") } }
        #expect(await events.next() == .queued(.background))

        worker.cleanup.open()
        let (chunks, error) = await consumer.value
        #expect(chunks == ["a", "b"])
        #expect(error == nil)
        try await next.value
        #expect(journal.entries == ["worker started", "worker cleanup done", "next"])
    }

    @Test func anUpstreamCancelledStopEndsAsCancelledAfterTheWorkerReturns() async throws {
        let probe = GateProbe()
        let journal = Journal()
        let worker = FakeWorker(journal: journal)
        worker.cleanup.open()
        let slot = MLXSessionSlot("model")
        let (chunks, error) = await drainAll(generation(probe, slot: slot) {
            worker.start([.chunk("a"), .cancelled], finishFirst: true)
        })
        #expect(chunks == ["a"])
        #expect(error is CancellationError)
        #expect(journal.entries == ["worker started", "worker cleanup done"])
        try await probe.gate.withPermit(.background) { journal.note("next") }
        #expect(journal.entries.last == "next")
    }

    @Test func cancellingBeforeTheFirstChunkCancelsAndDrainsTheWorker() async throws {
        let probe = GateProbe()
        let journal = Journal()
        let worker = FakeWorker(journal: journal)
        worker.cleanup.open()
        let slot = MLXSessionSlot("model")
        let consumer = Task {
            await drainAll(generation(probe, slot: slot) { worker.start([], runUntilCancelled: true) })
        }
        await worker.started.wait()
        consumer.cancel()
        let (chunks, error) = await consumer.value
        #expect(chunks.isEmpty)
        #expect(error == nil || error is CancellationError)
        try await probe.gate.withPermit(.background) { journal.note("next") }
        #expect(journal.entries == ["worker started", "worker cancelled", "worker cleanup done", "next"])
    }

    @Test func aGenerationCancelledWhileQueuedDoesNoNativeWork() async throws {
        let probe = GateProbe()
        var events = probe.events.makeAsyncIterator()
        let journal = Journal()
        let worker = FakeWorker(journal: journal)
        let hold = Latch()
        let slot = MLXSessionSlot("model")
        let owner = Task { try await probe.gate.withPermit(.interactive) { await hold.wait() } }
        #expect(await events.next() == .granted(.interactive))
        let consumer = Task {
            await drainAll(generation(probe, slot: slot, hint: .background) { worker.start([.chunk("a")]) })
        }
        #expect(await events.next() == .queued(.background))
        consumer.cancel()
        #expect(await events.next() == .cancelled(.background))
        hold.open()
        try await owner.value
        let (chunks, error) = await consumer.value
        #expect(chunks.isEmpty)
        #expect(error == nil || error is CancellationError)
        #expect(journal.entries.isEmpty)
    }

    @Test func aGenerationReachingAnUnloadedSessionFailsWithoutNativeWork() async throws {
        let probe = GateProbe()
        let journal = Journal()
        let worker = FakeWorker(journal: journal)
        let slot = MLXSessionSlot("model")
        await slot.unload(gate: probe.gate) { journal.note("cache cleared") }
        let (chunks, error) = await drainAll(generation(probe, slot: slot) { worker.start([.chunk("a")]) })
        #expect(chunks.isEmpty)
        #expect(error as? MLXLocalModelError == .sessionUnloaded)
        #expect(journal.entries == ["cache cleared"])
    }

    @Test func theHintChoosesTheProducerPriority() {
        #expect(AISchedulingHint.interactive.taskPriority == .userInitiated)
        #expect(AISchedulingHint.background.taskPriority == .utility)
        #expect(MLXWorkGate.shared === MLXWorkGate.shared)
        #expect(MLXLocalModelRuntime().gate === MLXLocalModelRuntime(limits: .init(maxKVTokens: 1_024)).gate)
    }
}
