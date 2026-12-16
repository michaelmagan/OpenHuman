import Foundation
import Synchronization

/// The drafts a composer in this process has open.
///
/// An open composer may hold typing it has not stored yet, so the stored copy of its draft is not what the person
/// means to send. A scheduled send asks `isOpen` and waits while the draft is open; `closes()` tells it when to look
/// again. Only this process's composers are known here.
public final class OpenDraftRegistry: Sendable {
    public static let shared = OpenDraftRegistry()

    private struct State {
        var counts: [DraftID: Int] = [:]
        var watchers: [UUID: AsyncStream<DraftID>.Continuation] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    /// A composer opened `draft`. Each call needs one matching `closed`.
    public func opened(_ draft: DraftID) {
        state.withLock { $0.counts[draft, default: 0] += 1 }
    }

    /// A composer let go of `draft`. Watchers hear about it once no composer has it open.
    public func closed(_ draft: DraftID) {
        let watchers = state.withLock { s -> [AsyncStream<DraftID>.Continuation] in
            guard let count = s.counts[draft] else { return [] }
            if count > 1 {
                s.counts[draft] = count - 1
                return []
            }
            s.counts[draft] = nil
            return Array(s.watchers.values)
        }
        for watcher in watchers { watcher.yield(draft) }
    }

    public func isOpen(_ draft: DraftID) -> Bool {
        state.withLock { $0.counts[draft] != nil }
    }

    public var openDrafts: Set<DraftID> {
        state.withLock { Set($0.counts.keys) }
    }

    /// Each draft that stops being open in any composer, from the time of the call on.
    public func closes() -> AsyncStream<DraftID> {
        let (stream, continuation) = AsyncStream.makeStream(of: DraftID.self, bufferingPolicy: .unbounded)
        let id = UUID()
        state.withLock { $0.watchers[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            _ = self?.state.withLock { $0.watchers.removeValue(forKey: id) }
        }
        return stream
    }
}
