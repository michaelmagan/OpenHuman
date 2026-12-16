import Foundation
import Synchronization

/// Shares one in-progress computation among concurrent callers that ask for the same key.
///
/// The first caller starts `operation` in a task of its own, which inherits that caller's priority and task-local
/// values. Later callers with the same key wait for its result instead of starting another computation. Each
/// caller waits on its own: cancelling one caller ends only that caller's wait with `AIError.cancelled`. The shared
/// task is cancelled only when every caller has stopped waiting. A finished, failed or abandoned flight is
/// forgotten, so the next caller with that key starts afresh.
///
/// Callers must only share a key when the work and its result are identical for all of them.
final class AISingleFlight<Value: Sendable>: Sendable {
    enum Event: Sendable, Hashable {
        case started(String)
        case joined(String)
        case left(String)
        case abandoned(String)
        case finished(String)
    }

    private enum Step { case cancelled, started, joined }

    private struct Flight {
        var id: UInt64
        var task: Task<Void, Never>?
        var waiters: [UInt64: Waiter] = [:]
    }

    private struct Waiter {
        var continuation: CheckedContinuation<(value: Value, joined: Bool), any Error>
        var joined: Bool
    }

    private struct State {
        var flights: [String: Flight] = [:]
        var nextID: UInt64 = 0

        mutating func makeID() -> UInt64 {
            defer { nextID &+= 1 }
            return nextID
        }
    }

    private let state = Mutex(State())
    private let observer = Mutex<(@Sendable (Event) -> Void)?>(nil)

    init() {}

    /// Sets a callback that sees each step. It runs synchronously and must not block.
    func observe(_ callback: (@Sendable (Event) -> Void)?) {
        observer.withLock { $0 = callback }
    }

    /// The number of keys with a computation in progress.
    var inFlight: Int { state.withLock { $0.flights.count } }

    /// Returns the shared result for `key` and whether this caller joined a computation another caller started.
    func run(_ key: String, _ operation: @escaping @Sendable () async throws -> Value) async throws
        -> (value: Value, joined: Bool)
    {
        let waiter = state.withLock { $0.makeID() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<(value: Value, joined: Bool), any Error>) in
                let step = state.withLock { state -> Step in
                    if Task.isCancelled { return .cancelled }
                    if state.flights[key] != nil {
                        state.flights[key]?.waiters[waiter] = Waiter(continuation: continuation, joined: true)
                        return .joined
                    }
                    let id = state.makeID()
                    var flight = Flight(id: id)
                    flight.waiters[waiter] = Waiter(continuation: continuation, joined: false)
                    flight.task = Task {
                        let result: Result<Value, any Error>
                        do { result = .success(try await operation()) } catch { result = .failure(error) }
                        self.finish(key, flight: id, result)
                    }
                    state.flights[key] = flight
                    return .started
                }
                switch step {
                case .cancelled:
                    continuation.resume(throwing: AIError.cancelled)
                case .started:
                    notify(.started(key))
                case .joined:
                    notify(.joined(key))
                }
            }
        } onCancel: {
            leave(key, waiter: waiter)
        }
    }

    private func finish(_ key: String, flight id: UInt64, _ result: Result<Value, any Error>) {
        let waiters = state.withLock { state -> [Waiter] in
            guard let flight = state.flights[key], flight.id == id else { return [] }
            state.flights[key] = nil
            return Array(flight.waiters.values)
        }
        notify(.finished(key))
        for waiter in waiters {
            waiter.continuation.resume(with: result.map { (value: $0, joined: waiter.joined) })
        }
    }

    private func leave(_ key: String, waiter: UInt64) {
        let (removed, abandoned) = state.withLock {
            state -> (Waiter?, Task<Void, Never>?) in
            guard var flight = state.flights[key], let removed = flight.waiters.removeValue(forKey: waiter) else {
                return (nil, nil)
            }
            if flight.waiters.isEmpty {
                state.flights[key] = nil
                return (removed, flight.task)
            }
            state.flights[key] = flight
            return (removed, nil)
        }
        guard let removed else { return }
        notify(.left(key))
        if let abandoned {
            abandoned.cancel()
            notify(.abandoned(key))
        }
        removed.continuation.resume(throwing: AIError.cancelled)
    }

    private func notify(_ event: Event) {
        observer.withLock { $0 }?(event)
    }
}
