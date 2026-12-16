import Foundation
import Synchronization
import Testing

@testable import OpenHumanAI

/// Suspends callers of `pause()` until `open()`. `entered` yields once for each caller that pauses.
final class TestLatch: Sendable {
    let entered: AsyncStream<Void>
    private let enteredSink: AsyncStream<Void>.Continuation
    private let state = Mutex<(open: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

    init() {
        (entered, enteredSink) = AsyncStream.makeStream()
    }

    func pause() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = state.withLock { state -> Bool in
                if state.open { return true }
                state.waiters.append(continuation)
                return false
            }
            enteredSink.yield()
            if resumeNow { continuation.resume() }
        }
    }

    func open() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.open = true
            defer { state.waiters.removeAll() }
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
    }
}

/// A value that escaping test closures can share.
final class LockedBox<Value: Sendable>: Sendable {
    private let state: Mutex<Value>

    init(_ value: Value) {
        state = Mutex(value)
    }

    func withLock<Result: Sendable>(_ body: (inout Value) -> Result) -> Result {
        state.withLock { body(&$0) }
    }

    var value: Value { state.withLock { $0 } }
}

/// Returns the next element that matches, skipping the others.
@discardableResult
func nextEvent<Element>(_ iterator: inout AsyncStream<Element>.Iterator, matching: (Element) -> Bool) async -> Element? {
    while let element = await iterator.next() {
        if matching(element) { return element }
    }
    return nil
}

@Suite struct EmbeddingAdmissionTests {
    private static func vectors(_ texts: [String]) -> [[Float]] {
        texts.map { [Float(String($0.dropFirst())) ?? -1] }
    }

    @Test func aQueryGoesAheadOfTheRemainingDocumentSlices() async throws {
        let (events, sink) = AsyncStream<EmbeddingAdmission.Event>.makeStream()
        let admission = EmbeddingAdmission(documentSliceSize: 4, observer: { sink.yield($0) })
        let log = LockedBox<[String]>([])
        let firstSlice = TestLatch()
        let queryLatch = TestLatch()
        let documents = (0..<10).map { "d\($0)" }

        let indexing = Task {
            try await admission.embed(documents, role: .document) { slice in
                log.withLock { $0.append(slice.joined(separator: ",")) }
                if slice.first == "d0" { await firstSlice.pause() }
                return Self.vectors(slice)
            }
        }
        var firstPaused = firstSlice.entered.makeAsyncIterator()
        _ = await firstPaused.next()

        let search = Task {
            try await admission.embed(["q"], role: .query) { texts in
                log.withLock { $0.append(texts.joined()) }
                await queryLatch.pause()
                return [[-1]]
            }
        }
        var queryPaused = queryLatch.entered.makeAsyncIterator()
        _ = await queryPaused.next()
        #expect(admission.activeQueries == 1)

        var iterator = events.makeAsyncIterator()
        firstSlice.open()
        await nextEvent(&iterator) { $0 == .documentHeld }
        #expect(log.withLock { $0 } == ["d0,d1,d2,d3", "q"])

        queryLatch.open()
        #expect(try await search.value == [[-1]])
        #expect(try await indexing.value == Self.vectors(documents))
        #expect(log.withLock { $0 } == ["d0,d1,d2,d3", "q", "d4,d5,d6,d7", "d8,d9"])
        #expect(admission.activeQueries == 0)
    }

    @Test func aDocumentBatchCancelledWhileHeldStopsBeforeItsNextSlice() async throws {
        let (events, sink) = AsyncStream<EmbeddingAdmission.Event>.makeStream()
        let admission = EmbeddingAdmission(documentSliceSize: 2, observer: { sink.yield($0) })
        let slices = LockedBox(0)
        let queryLatch = TestLatch()

        let search = Task {
            try await admission.embed(["q"], role: .query) { _ in
                await queryLatch.pause()
                return [[-1]]
            }
        }
        var queryPaused = queryLatch.entered.makeAsyncIterator()
        _ = await queryPaused.next()

        var iterator = events.makeAsyncIterator()
        let indexing = Task {
            try await admission.embed(["d1", "d2", "d3"], role: .document) { slice in
                slices.withLock { $0 += 1 }
                return Self.vectors(slice)
            }
        }
        await nextEvent(&iterator) { $0 == .documentHeld }
        indexing.cancel()
        await nextEvent(&iterator) { $0 == .documentCancelled }
        #expect(await aiError { _ = try await indexing.value } == .cancelled)
        #expect(slices.withLock { $0 } == 0)

        queryLatch.open()
        #expect(try await search.value == [[-1]])
    }

    @Test func documentsRunInSlicesWithoutWaitingWhenNoQueryIsActive() async throws {
        let admission = EmbeddingAdmission(documentSliceSize: 3)
        let sizes = LockedBox<[Int]>([])
        let documents = (0..<7).map { "d\($0)" }
        let vectors = try await admission.embed(documents, role: .document) { slice in
            sizes.withLock { $0.append(slice.count) }
            return Self.vectors(slice)
        }
        #expect(vectors == Self.vectors(documents))
        #expect(sizes.withLock { $0 } == [3, 3, 1])
    }

    @Test func aSliceWithTheWrongVectorCountIsRejected() async {
        let admission = EmbeddingAdmission(documentSliceSize: 2)
        let error = await aiError {
            _ = try await admission.embed(["d1", "d2"], role: .document) { _ in [[1]] }
        }
        #expect(error == .invalidOutput("vector count"))
    }
}
