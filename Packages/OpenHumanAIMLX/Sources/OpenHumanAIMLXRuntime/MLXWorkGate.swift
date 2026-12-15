import Foundation
import OpenHumanAI
import Synchronization

/// One permit for native MLX work, shared by every runtime instance and model directory in the process.
///
/// Model loads, generations and unloads each hold the permit for their whole native operation, so at most one
/// of them runs at a time. On release the permit passes to the oldest waiting interactive operation, then to
/// the oldest waiting background one. A waiter cancelled before admission leaves its queue and never runs.
///
/// Admission order is all the gate controls: it cannot preempt an operation that already holds the permit.
final class MLXWorkGate: Sendable {
    enum Event: Sendable, Hashable {
        case granted(AISchedulingHint)
        case queued(AISchedulingHint)
        case cancelled(AISchedulingHint)
        case released
    }

    static let shared = MLXWorkGate()

    private let queue: Queue

    /// `observer` sees each admission step in order. It runs on the gate and must not block.
    init(observer: (@Sendable (Event) -> Void)? = nil) {
        queue = Queue(observer: observer)
    }

    /// Runs `operation` while holding the permit and releases it when `operation` returns or throws.
    ///
    /// Throws `CancellationError` without running `operation` if the task is cancelled before or at admission.
    func withPermit<Result>(
        _ hint: AISchedulingHint, isolation: isolated (any Actor)? = #isolation,
        _ operation: () async throws -> Result
    ) async throws -> Result {
        try await queue.acquire(hint)
        let result: Result
        do {
            try Task.checkCancellation()
            result = try await operation()
        } catch {
            await queue.release()
            throw error
        }
        await queue.release()
        return result
    }

    /// Runs `operation` while holding the permit, waiting for it even if the task is cancelled.
    ///
    /// For maintenance that must not be skipped, such as releasing a model. Queued as interactive work.
    func withMaintenancePermit<Result>(
        isolation: isolated (any Actor)? = #isolation, _ operation: () -> Result
    ) async -> Result {
        await queue.acquireForMaintenance()
        let result = operation()
        await queue.release()
        return result
    }

    private actor Queue {
        private struct Waiter {
            let id: UInt64
            let continuation: CheckedContinuation<Void, any Error>
        }

        private let observer: (@Sendable (Event) -> Void)?
        private var held = false
        private var interactive: [Waiter] = []
        private var background: [Waiter] = []
        private var nextID: UInt64 = 0

        init(observer: (@Sendable (Event) -> Void)?) {
            self.observer = observer
        }

        func acquire(_ hint: AISchedulingHint) async throws {
            try Task.checkCancellation()
            if grantIfFree(hint) { return }
            let id = makeID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    guard !Task.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    enqueue(Waiter(id: id, continuation: continuation), hint)
                }
            } onCancel: {
                Task { await self.cancel(id) }
            }
        }

        func acquireForMaintenance() async {
            if grantIfFree(.interactive) { return }
            let id = makeID()
            // Only `cancel(_:)` resumes a waiter with an error, and it is never scheduled for this waiter.
            try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enqueue(Waiter(id: id, continuation: continuation), .interactive)
            }
        }

        func release() {
            observer?(.released)
            if !interactive.isEmpty {
                let next = interactive.removeFirst()
                observer?(.granted(.interactive))
                next.continuation.resume()
            } else if !background.isEmpty {
                let next = background.removeFirst()
                observer?(.granted(.background))
                next.continuation.resume()
            } else {
                held = false
            }
        }

        private func grantIfFree(_ hint: AISchedulingHint) -> Bool {
            guard !held else { return false }
            held = true
            observer?(.granted(hint))
            return true
        }

        private func makeID() -> UInt64 {
            defer { nextID &+= 1 }
            return nextID
        }

        private func enqueue(_ waiter: Waiter, _ hint: AISchedulingHint) {
            switch hint {
            case .interactive: interactive.append(waiter)
            case .background: background.append(waiter)
            }
            observer?(.queued(hint))
        }

        /// Removes a waiter that has not been admitted yet. A waiter already admitted is no longer queued; its
        /// owner sees the cancellation after admission and releases the permit itself.
        private func cancel(_ id: UInt64) {
            if let index = interactive.firstIndex(where: { $0.id == id }) {
                let waiter = interactive.remove(at: index)
                observer?(.cancelled(.interactive))
                waiter.continuation.resume(throwing: CancellationError())
            } else if let index = background.firstIndex(where: { $0.id == id }) {
                let waiter = background.remove(at: index)
                observer?(.cancelled(.background))
                waiter.continuation.resume(throwing: CancellationError())
            }
        }
    }
}

extension AISchedulingHint {
    /// The priority for a local producer task: user-initiated for interactive work, utility for background work.
    var taskPriority: TaskPriority {
        switch self {
        case .interactive: .userInitiated
        case .background: .utility
        }
    }
}

/// What a native generation worker reports to the stream that drains it.
enum MLXWorkerEvent: Sendable, Hashable {
    case chunk(String)
    case cancelled
}

/// Typed failures of a local MLX session.
public enum MLXLocalModelError: Error, Sendable, Hashable {
    /// The session released its model before this request was admitted.
    case sessionUnloaded
}

/// The loaded model of one session. Generations borrow it only after admission; unload empties it under the
/// permit.
final class MLXSessionSlot<Resource: Sendable>: Sendable {
    private let resource: Mutex<Resource?>

    init(_ resource: Resource) {
        self.resource = Mutex<Resource?>(resource)
    }

    func borrow() -> Resource? {
        resource.withLock { $0 }
    }

    /// Waits for the permit, drops the model reference, then runs `clearCache` before releasing the permit,
    /// so no generation or load overlaps the release.
    func unload(gate: MLXWorkGate, clearCache: () -> Void) async {
        await gate.withMaintenancePermit {
            empty()
            clearCache()
        }
    }

    /// Drops the reference synchronously, so nothing in this frame still holds the model when it returns.
    private func empty() {
        resource.withLock { $0 = nil }
    }
}

enum MLXGeneration {
    /// Streams text from a native worker that runs only while holding the permit.
    ///
    /// The producer task waits for admission, borrows the resource, calls `start` to create the worker, then
    /// forwards its chunks in order. The permit stays held until the worker task returns, including after the
    /// consumer stops listening, the producer is cancelled, or the worker reports a cancelled stop.
    static func stream<Resource: Sendable, Element: Sendable>(
        gate: MLXWorkGate, hint: AISchedulingHint, slot: MLXSessionSlot<Resource>,
        start: @escaping @Sendable (Resource) async throws -> (AsyncStream<Element>, Task<Void, Never>),
        classify: @escaping @Sendable (Element) -> MLXWorkerEvent?
    ) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task(priority: hint.taskPriority) {
                do {
                    try await gate.withPermit(hint) {
                        guard let resource = slot.borrow() else { throw MLXLocalModelError.sessionUnloaded }
                        let (events, worker) = try await start(resource)
                        try await drain(events, worker: worker, classify: classify, continuation: continuation)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Forwards the worker's chunks, then always awaits the worker before returning.
    ///
    /// A terminated consumer, task cancellation, or a cancelled stop cancels the worker, waits for it, and
    /// throws `CancellationError`. Normal completion waits for the worker too.
    static func drain<Element: Sendable>(
        _ events: AsyncStream<Element>, worker: Task<Void, Never>, classify: (Element) -> MLXWorkerEvent?,
        continuation: AsyncThrowingStream<String, Error>.Continuation
    ) async throws {
        let stoppedEarly = await withTaskCancellationHandler { () async -> Bool in
            for await element in events {
                if Task.isCancelled { return true }
                switch classify(element) {
                case .chunk(let text)?:
                    if case .terminated = continuation.yield(text) { return true }
                case .cancelled?:
                    return true
                case nil:
                    break
                }
            }
            return Task.isCancelled
        } onCancel: {
            worker.cancel()
        }
        if stoppedEarly { worker.cancel() }
        await worker.value
        if stoppedEarly || Task.isCancelled { throw CancellationError() }
    }
}
