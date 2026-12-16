import Foundation

public actor InMemoryAIResultCache: AIResultCache {
    private struct Entry {
        var value: CachedAIResult
        var expires: Date?
        var sequence: Int
        /// Every thread whose index lists this entry, so removing the entry can unlist it everywhere.
        var threadKeys: Set<String>
    }

    public static let defaultCapacity = 2_000
    private var entries: [String: Entry] = [:]
    private var threadIndex: [String: Set<String>] = [:]
    private var sequence = 0
    private let capacity: Int
    private let now: @Sendable () -> Date

    public init(capacity: Int = InMemoryAIResultCache.defaultCapacity, now: @escaping @Sendable () -> Date = { Date() }) {
        self.capacity = max(1, capacity)
        self.now = now
    }

    public func get(_ key: AICacheKey) async -> CachedAIResult? {
        guard let entry = entries[key.digest] else { return nil }
        if let expires = entry.expires, expires <= now() {
            remove(key.digest)
            return nil
        }
        return entry.value
    }

    public func put(_ key: AICacheKey, _ value: CachedAIResult, ttl: Duration?) async {
        sequence += 1
        let expires = ttl.map { now().addingTimeInterval(Self.seconds($0)) }
        var threadKeys = entries[key.digest]?.threadKeys ?? []
        if let threadKey = key.threadKey {
            threadKeys.insert(threadKey)
            threadIndex[threadKey, default: []].insert(key.digest)
        }
        entries[key.digest] = Entry(value: value, expires: expires, sequence: sequence, threadKeys: threadKeys)
        if entries.count > capacity, let oldest = entries.min(by: { $0.value.sequence < $1.value.sequence })?.key {
            remove(oldest)
        }
    }

    public func invalidate(threadKey: String) async {
        for digest in threadIndex[threadKey] ?? [] { remove(digest) }
        threadIndex[threadKey] = nil
    }

    public func removeAll() async {
        entries.removeAll()
        threadIndex.removeAll()
    }

    public var count: Int { entries.count }

    /// The number of digests held in the thread index. Each one belongs to a live entry.
    public var indexedDigestCount: Int { threadIndex.values.reduce(0) { $0 + $1.count } }

    /// The number of threads with at least one indexed entry.
    public var indexedThreadCount: Int { threadIndex.count }

    private func remove(_ digest: String) {
        guard let entry = entries.removeValue(forKey: digest) else { return }
        for threadKey in entry.threadKeys { unindex(digest, threadKey: threadKey) }
    }

    private func unindex(_ digest: String, threadKey: String) {
        guard var digests = threadIndex[threadKey] else { return }
        digests.remove(digest)
        threadIndex[threadKey] = digests.isEmpty ? nil : digests
    }

    static func seconds(_ duration: Duration) -> TimeInterval {
        let (seconds, attoseconds) = duration.components
        return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
    }
}
