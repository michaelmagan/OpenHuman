import Foundation
import Synchronization

/// Lets query embeddings go ahead of document indexing that shares the same embedding model.
///
/// Document batches are embedded in slices of at most `documentSliceSize` texts. Before each slice the batch
/// waits while any query embedding is in progress, so a search waits for at most one slice of indexing rather
/// than a whole batch. Queries are never held back. A document batch cancelled while it waits stops before its
/// next slice and throws `AIError.cancelled`.
///
/// A provider registers a query before it enters its own isolation, so call `embed(_:role:_:)` from a
/// nonisolated method and do the per-slice work inside `body`.
public final class EmbeddingAdmission: Sendable {
    public enum Event: Sendable, Hashable {
        case queryStarted
        case queryFinished
        /// A document slice is waiting because a query is in progress.
        case documentHeld
        /// A document slice starting at `offset` in its batch was admitted.
        case documentAdmitted(offset: Int)
        case documentCancelled
    }

    public static let defaultDocumentSliceSize = 4

    public let documentSliceSize: Int
    private let state = Mutex(State())
    private let observer: (@Sendable (Event) -> Void)?

    private struct State {
        var queries = 0
        var waiters: [(id: UInt64, continuation: CheckedContinuation<Void, any Error>)] = []
        var nextID: UInt64 = 0
    }

    /// `observer` sees each admission step. It runs synchronously and must not block.
    public init(documentSliceSize: Int = EmbeddingAdmission.defaultDocumentSliceSize,
                observer: (@Sendable (Event) -> Void)? = nil) {
        self.documentSliceSize = max(1, documentSliceSize)
        self.observer = observer
    }

    /// Embeds `texts`, calling `body` once for a query and once per slice for documents. Vectors are returned
    /// in input order.
    public func embed(
        _ texts: [String], role: EmbeddingRole, isolation: isolated (any Actor)? = #isolation,
        _ body: ([String]) async throws -> [[Float]]
    ) async throws -> [[Float]] {
        switch role {
        case .query:
            beginQuery()
            defer { endQuery() }
            if Task.isCancelled { throw AIError.cancelled }
            return try await body(texts)
        case .document:
            guard !texts.isEmpty else { return try await body(texts) }
            var vectors: [[Float]] = []
            vectors.reserveCapacity(texts.count)
            var start = 0
            while start < texts.count {
                try await admitDocument()
                observer?(.documentAdmitted(offset: start))
                let end = min(start + documentSliceSize, texts.count)
                let slice = try await body(Array(texts[start..<end]))
                guard slice.count == end - start else { throw AIError.invalidOutput("vector count") }
                vectors += slice
                start = end
            }
            return vectors
        }
    }

    /// The number of query embeddings in progress.
    public var activeQueries: Int { state.withLock { $0.queries } }

    private func beginQuery() {
        state.withLock { $0.queries += 1 }
        observer?(.queryStarted)
    }

    private func endQuery() {
        let released = state.withLock { state -> [CheckedContinuation<Void, any Error>] in
            state.queries -= 1
            guard state.queries == 0 else { return [] }
            defer { state.waiters.removeAll() }
            return state.waiters.map(\.continuation)
        }
        observer?(.queryFinished)
        for continuation in released { continuation.resume() }
    }

    private func admitDocument() async throws {
        if Task.isCancelled { throw AIError.cancelled }
        if state.withLock({ $0.queries == 0 }) { return }
        let id = state.withLock { state -> UInt64 in
            defer { state.nextID &+= 1 }
            return state.nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enum Decision { case admit, cancel, wait }
                let decision = state.withLock { state -> Decision in
                    if Task.isCancelled { return .cancel }
                    if state.queries == 0 { return .admit }
                    state.waiters.append((id, continuation))
                    return .wait
                }
                switch decision {
                case .admit:
                    continuation.resume()
                case .cancel:
                    observer?(.documentCancelled)
                    continuation.resume(throwing: AIError.cancelled)
                case .wait:
                    observer?(.documentHeld)
                }
            }
        } onCancel: {
            cancelWaiter(id)
        }
        if Task.isCancelled { throw AIError.cancelled }
    }

    private func cancelWaiter(_ id: UInt64) {
        let removed = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            guard let index = state.waiters.firstIndex(where: { $0.id == id }) else { return nil }
            return state.waiters.remove(at: index).continuation
        }
        guard let removed else { return }
        observer?(.documentCancelled)
        removed.resume(throwing: AIError.cancelled)
    }
}
