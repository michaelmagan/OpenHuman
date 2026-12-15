import Foundation
import Synchronization
import Testing

@testable import OpenHumanAI

@Suite struct InMemoryAIResultCacheTests {
    private static let value = CachedAIResult(
        payload: .text("line"), providerID: "fake", providerName: "Fake", dataLocation: .onDevice, model: nil,
        createdAt: fixedNow)

    private static func key(_ number: Int, thread: String?) -> AICacheKey {
        AICacheKey(digest: "digest-\(number)", threadKey: thread)
    }

    @Test func anExpiredEntryLeavesTheThreadIndex() async {
        let clock = Mutex(fixedNow)
        let cache = InMemoryAIResultCache(now: { clock.withLock { $0 } })
        await cache.put(Self.key(1, thread: "t1"), Self.value, ttl: .seconds(10))
        await cache.put(Self.key(2, thread: "t1"), Self.value, ttl: nil)
        clock.withLock { $0 += 11 }

        #expect(await cache.get(Self.key(1, thread: "t1")) == nil)
        #expect(await cache.count == 1)
        #expect(await cache.indexedDigestCount == 1)
        #expect(await cache.get(Self.key(2, thread: "t1")) != nil)
    }

    @Test func theIndexStaysBoundedAcrossEvictionOfManyThreads() async {
        let cache = InMemoryAIResultCache(capacity: 3)
        for number in 0..<500 {
            await cache.put(Self.key(number, thread: "thread-\(number)"), Self.value, ttl: nil)
        }
        #expect(await cache.count == 3)
        #expect(await cache.indexedDigestCount == 3)
        #expect(await cache.indexedThreadCount == 3)
        #expect(await cache.get(Self.key(499, thread: "thread-499")) != nil)
        #expect(await cache.get(Self.key(0, thread: "thread-0")) == nil)
    }

    @Test func anOverwrittenEntryIsListedUnderEachThreadAndRemovedFromAllOfThem() async {
        let cache = InMemoryAIResultCache(capacity: 2)
        await cache.put(Self.key(1, thread: "t1"), Self.value, ttl: nil)
        await cache.put(Self.key(1, thread: "t2"), Self.value, ttl: nil)
        #expect(await cache.count == 1)
        #expect(await cache.indexedThreadCount == 2)

        await cache.invalidate(threadKey: "t1")
        #expect(await cache.get(Self.key(1, thread: "t2")) == nil)
        #expect(await cache.indexedDigestCount == 0)
        #expect(await cache.indexedThreadCount == 0)

        await cache.put(Self.key(2, thread: "t3"), Self.value, ttl: nil)
        await cache.put(Self.key(2, thread: "t4"), Self.value, ttl: nil)
        await cache.put(Self.key(3, thread: nil), Self.value, ttl: nil)
        await cache.put(Self.key(4, thread: nil), Self.value, ttl: nil)
        #expect(await cache.count == 2)
        #expect(await cache.indexedDigestCount == 0)
        #expect(await cache.indexedThreadCount == 0)
    }
}
