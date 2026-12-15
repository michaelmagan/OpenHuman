import Foundation
import OpenHumanCore
import Synchronization

public struct StoreObservation<Value: Sendable & Equatable>: Sendable {
    /// What a change feed reports: the value read when observing began, then one `changed` per committed write that
    /// may affect it. A `changed` carries no value, so reporting it costs no query.
    public enum Event: Sendable {
        case value(Value)
        case changed
    }

    private let makeStream: @Sendable () -> AsyncThrowingStream<Value, Error>
    private let currentValue: (@Sendable () throws -> Value)?
    private let makeChanges: (@Sendable () -> AsyncThrowingStream<Event, Error>)?

    public init(values: @escaping @Sendable () -> AsyncThrowingStream<Value, Error>,
                current: (@Sendable () throws -> Value)? = nil,
                changes: (@Sendable () -> AsyncThrowingStream<Event, Error>)? = nil) {
        makeStream = values
        currentValue = current
        makeChanges = changes
    }

    public func values() -> AsyncThrowingStream<Value, Error> { makeStream() }

    /// The same values as `values()`, but read again at most once per `interval`. The first value arrives as soon as
    /// it is read. A change after a quiet `interval` is read at once; further changes inside the interval are read
    /// together when it ends, so the last committed state always arrives. Without a change feed and a current value
    /// this is `values()`.
    public func throttledValues(every interval: Duration, clock: any OHClock = SystemClock())
        -> AsyncThrowingStream<Value, Error> {
        guard interval > .zero, let current = currentValue, let makeChanges else { return makeStream() }
        return AsyncThrowingStream(Value.self, bufferingPolicy: .bufferingNewest(1)) { continuation in
            let signal = ObservationRefreshSignal<Value>()
            let changes = makeChanges()
            let listener = Task {
                do {
                    for try await event in changes { signal.receive(event) }
                    signal.end(nil)
                } catch {
                    signal.end(error)
                }
            }
            let refresher = Task {
                var last: Value?
                var seen = 0
                var readAt: Date?
                func publish(_ value: Value) {
                    readAt = clock.now
                    guard value != last else { return }
                    last = value
                    continuation.yield(value)
                }
                do {
                    while true {
                        switch await signal.next(after: seen) {
                        case .initial(let value):
                            publish(value)
                        case .changed:
                            if let readAt {
                                let due = readAt.addingTimeInterval(interval.timeInterval)
                                if clock.now < due { try await clock.sleep(until: due) }
                            }
                            seen = signal.generation
                            publish(try current())
                        case .ended(let error?) where !(error is CancellationError):
                            continuation.finish(throwing: error)
                            return
                        case .ended:
                            continuation.finish()
                            return
                        }
                    }
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                refresher.cancel()
                listener.cancel()
            }
        }
    }

    @MainActor
    public func start(scheduling: ObservationScheduling = .immediate,
                      onError: @escaping @MainActor (Error) -> Void,
                      onChange: @escaping @MainActor (Value) -> Void) -> ObservationToken {
        var last: Value?
        if scheduling == .immediate, let currentValue {
            do {
                let value = try currentValue()
                last = value
                onChange(value)
            } catch {
                onError(error)
            }
        }
        let stream = makeStream()
        let task = Task { @MainActor [last] in
            var previous = last
            do {
                for try await value in stream {
                    if value != previous {
                        previous = value
                        onChange(value)
                    }
                }
            } catch is CancellationError {
            } catch {
                onError(error)
            }
        }
        return ObservationToken { task.cancel() }
    }
}

public enum ObservationScheduling: Sendable { case immediate, async }

public final class ObservationToken: Sendable {
    private let onCancel: Mutex<(@Sendable () -> Void)?>

    public init(_ onCancel: @escaping @Sendable () -> Void) {
        self.onCancel = Mutex(onCancel)
    }

    public func cancel() {
        let action = onCancel.withLock { value -> (@Sendable () -> Void)? in
            defer { value = nil }
            return value
        }
        action?()
    }

    deinit { cancel() }
}

final class ObservationRefreshSignal<Value: Sendable & Equatable>: Sendable {
    enum Next {
        case initial(Value)
        case changed
        case ended((any Error)?)
    }

    private struct State {
        var initial: Value?
        var sawInitial = false
        var generation = 0
        var ended = false
        var failure: (any Error)?
        var waiter: CheckedContinuation<Void, Never>?
    }
    private let state = Mutex(State())

    var generation: Int { state.withLock { $0.generation } }

    func receive(_ event: StoreObservation<Value>.Event) {
        update { s in
            switch event {
            case .value(let value) where !s.sawInitial:
                s.sawInitial = true
                s.initial = value
            case .value, .changed:
                s.generation += 1
            }
        }
    }

    func end(_ error: (any Error)?) {
        update { s in
            guard !s.ended else { return }
            s.ended = true
            s.failure = error
        }
    }

    /// Waits for the first value, a change newer than `seen`, the end of the feed, or cancellation.
    func next(after seen: Int) async -> Next {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let ready = state.withLock { s -> Bool in
                    if s.initial != nil || s.generation > seen || s.ended || Task.isCancelled { return true }
                    s.waiter = continuation
                    return false
                }
                if ready { continuation.resume() }
            }
        } onCancel: {
            update { _ in }
        }
        return state.withLock { s -> Next in
            if let value = s.initial {
                s.initial = nil
                return .initial(value)
            }
            if s.ended { return .ended(s.failure) }
            if s.generation > seen { return .changed }
            return .ended(CancellationError())
        }
    }

    private func update(_ change: (inout State) -> Void) {
        let waiter = state.withLock { s -> CheckedContinuation<Void, Never>? in
            change(&s)
            defer { s.waiter = nil }
            return s.waiter
        }
        waiter?.resume()
    }
}
